// TurnBasedMovementComponent.as
//
// Drives a ship along a USplineComponent for a WEGO turn-based game, and
// owns its tractor-beam pickup behaviour along the way.

// MOVEMENT
//   Movement is driven externally: ATopDown_GameState exposes
//   NormalizedTurnProgress (0..1 over TurnDuration), advanced by whatever
//   owns turn playback — not by this component's own DeltaTime. Tick() just
//   samples MovementCurve at the current progress and places the actor.
//   PrecomputeMovementCurve() builds that curve via
//   UPathingUtils::GetMovementCurve2(), blending from OriginalNominalSpeed —
//   read BEFORE StartMovement() overwrites it with this turn's own nominal
//   speed, so at precompute time it still holds LAST turn's speed. That's
//   what gives continuous cross-turn acceleration/deceleration without a
//   dedicated "previous speed" field.
//
//   Setup order per turn: SetNextPathSegment() -> PrecomputeMovementCurve()
//   -> StartMovement() and plans any pickup stops). 
//   This component doesn't detect end-of-turn itself — no
//   OnMovementComplete event — the external turn driver reaching
//   NormalizedTurnProgress >= 1 is what ends a turn.
//
// PICKUP
//   PlanCollectionStops() scans registered PickupTargets against the
//   CURRENT path spline once per turn (from StartMovement()) and produces an
//   ordered TArray<FStopEvent>, each a cluster of nearby items reachable
//   from one stop point. While MovementState == StoppedForPickup, Tick()
//   claims tractor-beam slots up to MaxSimultaneousPickups and pulls items
//   in; normal spline sampling is skipped entirely. There's no easing to or
//   from a pickup stop by design — the ship holds position exactly where it
//   was, and resumes exactly where it left off: StoppedTimeEnd accumulates
//   how much NormalizedTurnProgress elapsed while stopped and is subtracted
//   back out when sampling the curve, so no curve rebuild is needed to
//   "pause" it.

event void FOnItemCollected(AActor CollectedItem, FGameItem Item);
event void FOnPickupStart();
event void FOnPickupEnd();

enum EShipMovementState
{
    //States when turn is paused
    NoPathDefined,
    HasPathDefined,
    //States when turn is executing
    Moving,
    StoppedForPickup,
    Stopped
};

struct FBeamState
{
    AActor Item = nullptr;
    int32 BeamIndex = 0;
};

struct FStopEvent
{
    float StopDistance = 0.0;
    FVector StopLocation = FVector::ZeroVector;
    TArray<AActor> PendingItems;

    FStopEvent(float InStopDistance, FVector InStopLocation, TArray<AActor> InPendingItems)
    {
        StopDistance = InStopDistance;
        StopLocation = InStopLocation;
        PendingItems = InPendingItems;
    }
};

struct FTurnState
{
    TArray<FBeamState> ActiveBeams;
    TArray<AActor> BeamQueue;
    TArray<FStopEvent> RemainingPlan;
};

// Helper struct for internal calculation in PlanCollectionStops
struct FItemWindow
{
    AActor Item;
    float Entry;
    float Exit;
    float OptDist;
    float ActualDist;

    int opCmp(const FItemWindow& Other) const
    {
        if (OptDist < Other.OptDist) 
            return -1;
        if (OptDist > Other.OptDist) 
            return 1;

        return 0;
    }

    FItemWindow(AActor InItem, float InEntry, float InExit, float InOptDist, float InActualList)
    {
        Item = InItem;
        Entry = InEntry;
        Exit = InExit;
        OptDist = InOptDist;
        ActualDist = InActualList;
    }
};

class UTurnBasedMovementComponent : UActorComponent
{
    UTurnResolutionSubsystem TRS;

    UPROPERTY() FOnPickupStart OnPickupStart;
    UPROPERTY() FOnPickupEnd OnPickupEnd;

    // ------------------------------------------------------------------
    // Movement
    // ------------------------------------------------------------------
    UPROPERTY() TArray<float32> CheckpointDistances;
    UPROPERTY() float CurrentSpeed = 5000.0;
    UPROPERTY() float ZLevel = 810.0;

    UPROPERTY() USplineComponent PathSpline;
    UPROPERTY() float StartDistance = 0.0;
    UPROPERTY() float EndDistance = 1000.0;

    UPROPERTY() EShipMovementState MovementState = EShipMovementState::NoPathDefined;
    private UCurveFloat MovementCurve; // normTime [0,1] -> normDist [0,1]

    UPROPERTY() float OriginalNominalSpeed = 0.0;
    private float SegmentLength = 0.0;
    private float StoppedTimeStart, StoppedTimeEnd = 0;
    private FVector OriginalDirection = FVector::ZeroVector;

    // ------------------------------------------------------------------
    // Pickup
    // ------------------------------------------------------------------
    UPROPERTY()
    FTurnState CurrentTurnState;

    UPROPERTY(Category = "Pickup") float TractorBeamRadius = 700.0;
    UPROPERTY(Category = "Pickup") float TractorBeamPullSpeed = 2500.0;
    UPROPERTY(Category = "Pickup") int32 MaxSimultaneousPickups = 3;

    private TArray<AActor> PickupTargets;
    private TArray<AActor> TempTargets;

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------
    UPROPERTY()
    FOnItemCollected OnItemCollected;

    // ==================================================================
    // Engine lifecycle
    // ==================================================================

    UFUNCTION(BlueprintOverride)
    void BeginPlay()
    {
        SetComponentTickEnabled(false);
        //CachedGameState = Cast<ATopDown_GameState>(Gameplay::GetGameState());
        TRS = UTurnResolutionSubsystem::Get();
    }

    UFUNCTION(BlueprintOverride)
    void Tick(float DeltaSeconds)
    {
        if (MovementState == EShipMovementState::StoppedForPickup)
        {
            TickPickup(DeltaSeconds);
            return;
        }

        if (PathSpline == nullptr || MovementState != EShipMovementState::Moving)
            return;

        // --- Position update ---
        float NormDist  = MovementCurve.GetFloatValue(TRS.NormalizedTurnProgress - StoppedTimeEnd);
        float WorldDist = StartDistance + NormDist * SegmentLength;
        Owner.SetActorLocation(PathSpline.GetLocationAtDistanceAlongSpline(WorldDist, ESplineCoordinateSpace::World));

        // --- Pickup: have we reached the next planned stop? ---
        if (CurrentTurnState.RemainingPlan.IsValidIndex(0))
        {
            float CurrentSplineDist = PathSpline.GetDistanceAlongSplineAtLocation(Owner.ActorLocation, ESplineCoordinateSpace::World);
            float TargetStopDist = CurrentTurnState.RemainingPlan[0].StopDistance;

            const float ArrivalTolerance = 15.0;
            if (Math::Abs(CurrentSplineDist - TargetStopDist) <= ArrivalTolerance || CurrentSplineDist >= TargetStopDist)
            {
                StopForPickup();
                ExecuteNextStop();
            }
        }
    }

    // ==================================================================
    // Turn lifecycle
    // ==================================================================

    UFUNCTION()
    bool SetNextPathSegment()
    {
        if (PathSpline == nullptr) return false;
        if (HasPathDefined())
        {
            CheckpointDistances.Empty();

            // TODO: If ship speed has changed, the path has to be rebuilt.
            // Bug: Recalculating the path can sometimes produce a very short segment
            // at the end of the path. Some path shortening must be done. Something
            // like <200 units.
            float CurrentDistance = PathSpline.GetDistanceAlongSplineAtLocation(Owner.ActorLocation, ESplineCoordinateSpace::World);
            CheckpointDistances.Add(CurrentDistance);
            for (float d = CurrentDistance + CurrentSpeed; d < PathSpline.GetSplineLength(); d += CurrentSpeed)
            {
                CheckpointDistances.Add(d);
            }
            CheckpointDistances.Add(PathSpline.GetSplineLength());

            StartDistance = CheckpointDistances[0];
            EndDistance   = CheckpointDistances[1];
            return true;
        }

        // Reached the end of the path or there is no path defined, we don't do anything
        StopMovement();
        CancelPath();
        return false;
    }

    UFUNCTION()
    void PrecomputeMovementCurve()
    {
        SegmentLength = EndDistance - StartDistance;
        if (SegmentLength <= KINDA_SMALL_NUMBER)
        {
            MovementState = EShipMovementState::NoPathDefined;
            return;
        }

        FPathProperties Path;
        Path.EaseFraction = 0.1;
        Path.SampleInterval = 100;
        MovementCurve = UPathingUtils::GetMovementCurve2(PathSpline, StartDistance, SegmentLength, TRS.TurnDuration, OriginalNominalSpeed, Path);
    }

    UFUNCTION()
    void StartMovement()
    {
        for (AActor ItemActor : TempTargets)
        {
            UnregisterTarget(ItemActor, true);
        }
        TempTargets.Empty();

        bool bImmediatePickup = false;
        PlanCollectionStops(PickupTargets, bImmediatePickup);

        if (!HasPathDefined())
        {
            MovementState = (bImmediatePickup) ? EShipMovementState::StoppedForPickup : EShipMovementState::Stopped;
            SetComponentTickEnabled(true);
            SegmentLength = 0.0;
            return;
        }

        MovementState = (bImmediatePickup) ? EShipMovementState::StoppedForPickup : EShipMovementState::Moving;
        OriginalNominalSpeed = (TRS.TurnDuration > 0.0) ? (SegmentLength / TRS.TurnDuration) : 0.0;
        OriginalDirection = PathSpline.GetDirectionAtDistanceAlongSpline(EndDistance, ESplineCoordinateSpace::World);
        StoppedTimeStart = 0.0;
        StoppedTimeEnd = 0.0;
        if (bImmediatePickup)
        {
            StopForPickup(true);
        }
        SetComponentTickEnabled(true);
    }

    UFUNCTION()
    void StopMovement()
    {
        MovementState = HasPathDefined() ? EShipMovementState::HasPathDefined : EShipMovementState::NoPathDefined;
        
        SetComponentTickEnabled(false);
        for (AActor ItemActor : TempTargets)
        {
            UnregisterTarget(ItemActor, true);
        }
    }

    UFUNCTION()
    void StopForPickup(bool bImmediateStop = false)
    {
        if (!IsMoving())
            return;

        StoppedTimeStart = TRS.NormalizedTurnProgress;

        MovementState = EShipMovementState::StoppedForPickup;
        OnPickupStart.Broadcast();
    }

    UFUNCTION()
    void ResumeFromPickup()
    {
        
        if (!HasPathDefined())
        {
            MovementState = EShipMovementState::Stopped;
            OnPickupEnd.Broadcast();
            return;
        }

        StoppedTimeEnd = StoppedTimeEnd + TRS.NormalizedTurnProgress - StoppedTimeStart;

        MovementState = EShipMovementState::Moving;
        OnPickupEnd.Broadcast();
    }

    // ==================================================================
    // Queries
    // ==================================================================

    UFUNCTION(BlueprintPure)
    bool IsMoving() const
    {
        return MovementState == EShipMovementState::Moving;
    }

    UFUNCTION(BlueprintPure)
    bool IsStoppedForPickup() const
    {
        return MovementState == EShipMovementState::StoppedForPickup;
    }

    UFUNCTION(BlueprintPure)
    bool IsStopped() const
    {
        return MovementState == EShipMovementState::Stopped;
    }

    UFUNCTION()
    int32 PathDurationInTurns() const
    {
        return CheckpointDistances.Num() - 1;
    }

    float GetOriginalNominalSpeed() const
    {
        return OriginalNominalSpeed;
    }

    UFUNCTION(BlueprintPure)
    bool HasPathDefined() const
    {
        return CheckpointDistances.Num() >= 1 && CheckpointDistances.Last() - StartDistance > 1.0;
    }

    
    UFUNCTION(BlueprintPure)
    FVector GetPathStartLocation()
    {
        return PathSpline.GetLocationAtDistanceAlongSpline(StartDistance, ESplineCoordinateSpace::World);
    }

    //Returns the world location of the current path's location at the end of the turn
    UFUNCTION(BlueprintPure)
    FVector GetPathEndOfTurnLocation()
    {
        return PathSpline.GetLocationAtDistanceAlongSpline(EndDistance, ESplineCoordinateSpace::World);
    }

    UFUNCTION(BlueprintPure)
    int GetPathDistance()
    {
        float ScaledDistance = Math::Min(PathSpline.GetSplineLength() - StartDistance, CurrentSpeed * CheckpointDistances.Num()) / 10.0;
        return Math::RoundToInt(ScaledDistance);
    }

    UFUNCTION(BlueprintPure)
    float GetRemainingPathDistance()
    {
        //TODO: On tick we already calculate the current distance, maybe reuse it here?
        return PathSpline.SplineLength - PathSpline.GetDistanceAlongSplineAtLocation(GetOwner().ActorLocation, ESplineCoordinateSpace::World);
    }

    UFUNCTION(BlueprintPure)
    float GetInstantSpeed()
    {
        return SegmentLength;
        //float Speed = UPathingUtils::EvalCurveDerivative(MovementCurve, CachedGameState.NormalizedTurnProgress) * SegmentLength;
        //return MovementCurve != nullptr ? Speed : 0.0;
    }

    UFUNCTION(BlueprintPure)
    float GetEvalSpeed()
    {
        float Speed = UPathingUtils::EvalCurveDerivative(MovementCurve, TRS.NormalizedTurnProgress) * SegmentLength;
        return MovementCurve != nullptr ? Speed : 0.0;
    }

    UFUNCTION(BlueprintPure)
    FVector GetVelocity()
    {
        return FVector(GetInstantSpeed()) * GetOwner().ActorForwardVector;
    }

    // ==================================================================
    // Path building
    // ==================================================================

    UFUNCTION()
    bool SetPath(FVector DestinationLocation, FVector &out AdjustedLocation, int32 &out Distance, int32 &out Days)
    {

        if (CurrentSpeed <= 0.0) return false;
        
        AdjustedLocation = FVector::ZeroVector;
        Distance = 0;
        Days = 0;

        if (PathSpline == nullptr)
        {
            Warning("TurnBasedMovementComponent::SetPath: PathSpline is null.");
            return false;
        }

        if (Owner == nullptr)
            return false;

        // All points are flattened to ZLevel so the path is always horizontal.
        FVector CurrentLocation = FVector(Owner.ActorLocation.X, Owner.ActorLocation.Y, ZLevel);
        FVector Destination     = FVector(DestinationLocation.X, DestinationLocation.Y, ZLevel);
        FVector ForwardVector   = OriginalDirection != FVector::ZeroVector ? OriginalDirection
            : FVector(Owner.ActorForwardVector.X, Owner.ActorForwardVector.Y, 0.0).GetSafeNormal();

        UPathingUtils::CreateNewPath(PathSpline, CurrentLocation, ForwardVector, ZLevel, Destination, 400.0, FPathProperties(), CurrentSpeed);

        float PathLength = PathSpline.GetSplineLength();

        CheckpointDistances.Empty();
        StartDistance = 0.0;
        EndDistance   = Math::Min(CurrentSpeed, PathLength);

        CheckpointDistances.Add(StartDistance);
        for (float d = CurrentSpeed; d < PathLength; d += CurrentSpeed)
        {
            CheckpointDistances.Add(d);
        }

        if (PathLength - CheckpointDistances.Last() > 10.0)
        {
            CheckpointDistances.Add(PathLength);
        }

        AdjustedLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
        float ScaledDistance = Math::Min(PathSpline.GetSplineLength() - StartDistance, CurrentSpeed * CheckpointDistances.Num()) / 10.0;
        Distance = Math::RoundToInt(ScaledDistance);
        Days = PathDurationInTurns();

        MovementState = (MovementState == EShipMovementState::NoPathDefined) ? EShipMovementState::HasPathDefined : MovementState;
        return true;
    }

    //Use when turn is paused and we clicked ourselves or if an invalid equipment configuration made us unable to move
    UFUNCTION()
    void CancelPath()
    {
        StartDistance = 0.0;
        EndDistance   = 0.0;
        CheckpointDistances.Empty();
        OriginalDirection = FVector::ZeroVector;
        MovementState = EShipMovementState::NoPathDefined;
    }

    UFUNCTION()
    void CancelPathQueueing(FVector &out AdjustedLocation, int32 &out Distance, int32 &out Days)
    {
        AdjustedLocation = FVector::ZeroVector;
        Distance = 0;
        Days = 0;

        if (PathSpline == nullptr || Owner == nullptr)
            return;

        FVector EndPoint = PathSpline.GetLocationAtDistanceAlongSpline(EndDistance, ESplineCoordinateSpace::World);
        int32 SplitIdx = Math::RoundToInt(PathSpline.FindInputKeyClosestToWorldLocation(EndPoint));

        // Remove every point that exists AFTER our SplitIdx
        while (PathSpline.GetNumberOfSplinePoints() > SplitIdx + 1)
        {
            PathSpline.RemoveSplinePoint(PathSpline.GetNumberOfSplinePoints() - 1, false);
        }
        PathSpline.UpdateSpline();

        int32 DeletionIndex = -1;
        for (int32 i = 0; i < CheckpointDistances.Num(); i++)
        {
            // Use a slightly larger epsilon for the checkpoint search to avoid
            // double-adding the current turn
            if (CheckpointDistances[i] >= EndDistance - 0.1f)
            {
                DeletionIndex = i;
                break;
            }
        }

        if (DeletionIndex != -1)
        {
            CheckpointDistances.RemoveAt(DeletionIndex);
        }

        AdjustedLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
        float ScaledDistance = Math::Min(PathSpline.GetSplineLength() - StartDistance, CurrentSpeed * CheckpointDistances.Num()) / 10.0;
        Distance = Math::RoundToInt(ScaledDistance);
        Days = Math::CeilToInt(Distance * 1.0 / (CurrentSpeed / 10.0));
    }

    UFUNCTION()
    bool UpdateSpeed(float ShipSpeedStat, FVector&out AdjustedLocation, int&out Distance, int&out Days)
    {
        if (ShipSpeedStat <= 0.0)
        {
            CancelPath();
            CurrentSpeed = 0.0;
            return false;
        }

        CurrentSpeed = ShipSpeedStat * 10; //Max Speed Stat is the ShipState's Stat, 
        //Note cannot be set to 0 otherwise clicking a new path crashes the script

        //This allows using Afterburner mid turn without changing the path
        if (MovementState != EShipMovementState::HasPathDefined) return false; 

        TArray<FVector> Waypoints = GetPathWaypoints();

        if (Waypoints.Num() <= 0) return false;

        SetPath(Waypoints[0], AdjustedLocation, Distance, Days);

        if (Waypoints.Num() > 1)
        {
            for (int32 i = 1; i < Waypoints.Num(); i++)
            {
                SetNewWaypoint(Waypoints[i], AdjustedLocation, Distance, Days);
            }
        }
        return true;
    }

    UFUNCTION()
    void UpdateCheckpoints()
    {
        if (CurrentSpeed <= 0.0) return;

        float PathLength = PathSpline.SplineLength;
        
        StartDistance = 0.0;
        EndDistance   = Math::Min(CurrentSpeed, PathLength);

        CheckpointDistances.Empty();
        CheckpointDistances.Add(StartDistance);
        for (float d = CurrentSpeed; d < PathLength; d += CurrentSpeed)
        {
            CheckpointDistances.Add(d);
        }

        if (PathLength - CheckpointDistances.Last() > 10.0)
        {
            CheckpointDistances.Add(PathLength);
        }
    }

    //Assumes a well formed path in the point count of 4 + 3n
    UFUNCTION()
    TArray<FVector> GetPathWaypoints()
    {
        TArray<FVector> Waypoints;
        if (PathSpline == nullptr || Owner == nullptr)
            return Waypoints;

        // Where the ship actually is on the path. StartDistance is where the *last
        // turn began* and goes stale as soon as that turn plays out.
        const float ShipDist = GetShipSplineDist();

        // Covers float error when a turn ends exactly on a waypoint.
        const float ReachedTolerance = 10.0;

        // Waypoints are every 3rd point: 3, 6, 9... (index 0 is the path's own start)
        for (int i = 3; i < PathSpline.GetNumberOfSplinePoints(); i += 3)
        {
            // Already reached (or standing on it). Re-adding it makes SetPath loop back to it.
            if (PathSpline.GetDistanceAlongSplineAtSplinePoint(i) <= ShipDist + ReachedTolerance)
                continue;

            Waypoints.Add(PathSpline.GetLocationAtSplinePoint(i, ESplineCoordinateSpace::World));
        }
        return Waypoints;
    }

    UFUNCTION()
    bool QueuePathMidTurn(FVector DestinationLocation, FVector &out AdjustedLocation, int&out Distance, int&out Days)
    {
        if (PathSpline == nullptr || Owner == nullptr)
            return false;

        if (MovementState != EShipMovementState::NoPathDefined)
        {
            float SampleDist = Math::Max(0.0, EndDistance - 0.1);
            FVector EndPoint = PathSpline.GetLocationAtDistanceAlongSpline(EndDistance, ESplineCoordinateSpace::World);
            FVector ForwardVector = PathSpline.GetDirectionAtDistanceAlongSpline(SampleDist, ESplineCoordinateSpace::World);
            FVector Destination = FVector(DestinationLocation.X, DestinationLocation.Y, ZLevel);

            // 1. TRUNCATE FIRST
            for (int i = PathSpline.GetNumberOfSplinePoints() - 1; i >= 0; i--)
            {
                if (PathSpline.GetDistanceAlongSplineAtSplinePoint(i) > EndDistance + 0.5)
                {
                    PathSpline.RemoveSplinePoint(i, false);
                }
            }
            PathSpline.UpdateSpline();

            // 2. ADD OR REUSE ANCHOR (Shared Point)
            int AnchorIdx = PathSpline.GetNumberOfSplinePoints() - 1;
            float TailDist = PathSpline.GetDistanceAlongSplineAtSplinePoint(AnchorIdx);

            if (Math::Abs(TailDist - EndDistance) > 0.1)
            {
                PathSpline.AddSplinePoint(EndPoint, ESplineCoordinateSpace::World, false);
                AnchorIdx = PathSpline.GetNumberOfSplinePoints() - 1;
            }
            else
            {
                PathSpline.SetLocationAtSplinePoint(AnchorIdx, EndPoint, ESplineCoordinateSpace::World, false);
            }

            // 3. FIX THE "HANDOVER" SEGMENT (Point before Anchor -> Anchor)
            if (AnchorIdx > 0)
            {
                int32 PrevIdx = AnchorIdx - 1;
                FVector PrevLoc = PathSpline.GetLocationAtSplinePoint(PrevIdx, ESplineCoordinateSpace::World);
                float HandoverDist = PrevLoc.Distance(EndPoint);
                FVector HandoverDir = (EndPoint - PrevLoc).GetSafeNormal();

                // Fix Leave Tangent of the point BEFORE the shared point
                PathSpline.SetTangentsAtSplinePoint(PrevIdx,
                    PathSpline.GetArriveTangentAtSplinePoint(PrevIdx, ESplineCoordinateSpace::World),
                    HandoverDir * HandoverDist,
                    ESplineCoordinateSpace::World, false);

                // Fix Arrive Tangent of the SHARED point (Point 0 of the turn)
                PathSpline.SetTangentsAtSplinePoint(AnchorIdx,
                    HandoverDir * HandoverDist,
                    PathSpline.GetLeaveTangentAtSplinePoint(AnchorIdx, ESplineCoordinateSpace::World),
                    ESplineCoordinateSpace::World, false);
            }

            PathSpline.UpdateSpline();
            //4. Compensate for the fact that we may delete some points in between the curve to maintain the 4 +3n point count
            PadSplineToFormula(AnchorIdx);
            // 5. APPEND THE NEW PATH
            UPathingUtils::AddPointsToPath(PathSpline, EndPoint, ForwardVector, Destination,
                 400.0, EndDistance, ZLevel, CurrentSpeed, FPathProperties());


            float PathLength = PathSpline.GetSplineLength();
            float StartingDistance = CheckpointDistances[0];
            float EndingDistance = EndDistance;

            CheckpointDistances.Empty();
            CheckpointDistances.Add(StartingDistance);
            CheckpointDistances.Add(EndingDistance);
            for (float d = EndDistance + CurrentSpeed; d < PathLength; d += CurrentSpeed)
            {
                CheckpointDistances.Add(d);
            }

            if (PathLength - CheckpointDistances.Last() >= 10.0)
            {
                CheckpointDistances.Add(PathLength);
            }

            AdjustedLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
            float RemainingLen = PathSpline.GetSplineLength() - EndDistance;
            Distance = Math::RoundToInt(RemainingLen / 10.0);
            Days = PathDurationInTurns();

            return true;
        }

        SetPath(DestinationLocation, AdjustedLocation, Distance, Days);
        return true;
    }

    UFUNCTION()
    bool SetRotatedPath(FVector StartLocation, FVector DragEndLocation, int32 &out Distance, int32 &out Days, FVector &out AdjustedLocation)
    {
        Distance = 0;
        Days = 0;
        AdjustedLocation = FVector::ZeroVector;

        if (PathSpline == nullptr || Owner == nullptr)
            return false;

        FVector StartPos = FVector(Owner.ActorLocation.X, Owner.ActorLocation.Y, ZLevel);
        FVector StartDir = FVector(Owner.ActorForwardVector.X, Owner.ActorForwardVector.Y, 0.0).GetSafeNormal();
        FVector EndPos = FVector(StartLocation.X, StartLocation.Y, ZLevel);
        FVector EndDir = (DragEndLocation - StartLocation).GetSafeNormal();

        TArray<FPathPoint> Points = UPathingUtils::BuildRotatedDubinsPath(StartPos, StartDir, EndPos, EndDir, CurrentSpeed, ZLevel, FPathProperties());

        PathSpline.ClearSplinePoints(false);
        PathSpline.SetDefaultUpVector(FVector(0.0, 0.0, 1.0), ESplineCoordinateSpace::World);

        for (int32 p = 0; p < Points.Num(); p++)
        {
            // Add point without updating yet
            PathSpline.AddSplinePoint(Points[p].Location, ESplineCoordinateSpace::World, false);
            PathSpline.SetSplinePointType(p, ESplinePointType::CurveCustomTangent, false);

            // Apply Arrive and Leave tangents separately
            PathSpline.SetTangentsAtSplinePoint(p, Points[p].ArriveTangent, Points[p].LeaveTangent, ESplineCoordinateSpace::World, false);
        }

        PathSpline.UpdateSpline();

        float PathLength = PathSpline.GetSplineLength();
        CheckpointDistances.Empty();
        StartDistance = 0.0;
        EndDistance   = Math::Min(CurrentSpeed, PathLength);

        CheckpointDistances.Add(StartDistance);
        for (float d = CurrentSpeed; d < PathLength; d += CurrentSpeed)
        {
            CheckpointDistances.Add(d);
        }

        if (PathLength - CheckpointDistances.Last() > 10.0)
        {
            CheckpointDistances.Add(PathLength);
        }

        AdjustedLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
        float ScaledDistance = Math::Min(PathSpline.GetSplineLength() - StartDistance, CurrentSpeed * CheckpointDistances.Num()) / 10.0;
        Distance = Math::RoundToInt(ScaledDistance);
        Days = Math::CeilToInt((float(Distance) - 1.0) / (CurrentSpeed / 10.0));

        MovementState = EShipMovementState::HasPathDefined;
        return true;
    }

    UFUNCTION()
    bool SetNewWaypoint(const FVector DestinationLocation, FVector&out AdjustedLocation, int32&out Distance, int32&out Days)
    {
        if (PathSpline == nullptr || Owner == nullptr)
                return false;

        const FVector CurrentLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
        const FVector Destination     = FVector(DestinationLocation.X, DestinationLocation.Y, ZLevel);
        const FVector ForwardVector   = PathSpline.GetDirectionAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);

        //2xMaxR is the minimum distance required for a new waypoint
        if (!(DestinationLocation.Distance(CurrentLocation) * 0.5f > FPathProperties().DubinsTurnRadius + CurrentSpeed / 50.f))
            return false;

        //bool bAdjustedPath = 
        UPathingUtils::AddPointsToPath(PathSpline, CurrentLocation, ForwardVector, Destination, 400, EndDistance, ZLevel, CurrentSpeed, FPathProperties());

        //if (bAdjustedPath) return false;
        const float PathLength = PathSpline.GetSplineLength();

        CheckpointDistances.Empty();

        float CurrentDistance = PathSpline.GetDistanceAlongSplineAtLocation(GetOwner().ActorLocation, ESplineCoordinateSpace::World);
        CheckpointDistances.Add(CurrentDistance);
        for (float d = CurrentDistance + CurrentSpeed; d < PathSpline.GetSplineLength(); d += CurrentSpeed)
        {
            CheckpointDistances.Add(d);
        }

        if (PathLength - CheckpointDistances.Last() > 10.f)
        {
            CheckpointDistances.Add(PathLength);
        }
        AdjustedLocation = PathSpline.GetLocationAtDistanceAlongSpline(PathSpline.GetSplineLength(), ESplineCoordinateSpace::World);
        const float ScaledDistance = Math::Min((PathSpline.GetSplineLength() - StartDistance), CurrentSpeed * CheckpointDistances.Num()) / 10.f;
        Distance = Math::RoundToInt(ScaledDistance);
        Days = PathDurationInTurns();

        return true;
    }

    // ==================================================================
    // Pickup target API
    // ==================================================================

    UFUNCTION(BlueprintCallable, Category = "Pickup")
    void AddPickupTarget(AActor ItemActor)
    {
        if (ItemActor == nullptr)
            return;

        ULootComponent PC = ItemActor.GetComponentByClass(ULootComponent);
        if (PC == nullptr || PC.IsCollected())
            return;

        if (PickupTargets.Contains(ItemActor))
            return;

        PickupTargets.Add(ItemActor);
        TempTargets.Remove(ItemActor);
        PC.OnItemPickedUp.AddUFunction(this, n"HandleItemPickedUp");
        ItemActor.OnDestroyed.AddUFunction(this, n"HandleItemDestroyed");
    }

    UFUNCTION(BlueprintCallable, Category = "Pickup")
    void RemovePickupTarget(AActor ItemActor)
    {
        if (ItemActor != nullptr)
        {
            PickupTargets.Remove(ItemActor);
            TempTargets.Add(ItemActor);
        }
    }

    UFUNCTION(BlueprintCallable, Category = "Pickup")
    void ClearAllPickupTargets()
    {
        TArray<AActor> Copy = PickupTargets;
        for (AActor Target : Copy)
        {
            if (Target != nullptr)
                UnregisterTarget(Target, true);
        }
        PickupTargets.Empty();
    }

    //Normalized item location
    private FVector GetItemLocation(AActor ItemActor)
    {
        return FVector(ItemActor.GetActorLocation().X, ItemActor.GetActorLocation().Y, ZLevel);
    }
    
    private bool IsItemBeingPulled(AActor Item) const
    {
        if (Item == nullptr)
            return false;

        for (const FBeamState& Beam : CurrentTurnState.ActiveBeams)
        {
            if (Beam.Item == Item)
            {
                return true;
            }
        }

        return false;
    }

    private TArray<FItemWindow> ComputeReachableWindows(const TArray<AActor>& CandidateItems)
    {
        TArray<FItemWindow> Windows;

        for (AActor Item : CandidateItems)
        {
            if (Item == nullptr || IsItemBeingPulled(Item))
                continue;

            FVector ItemLoc = GetItemLocation(Item);
            float OptDist = GetClosestSplineDist(ItemLoc);
            float ActualDist = ItemLoc.Distance(
                PathSpline.GetLocationAtDistanceAlongSpline(OptDist, ESplineCoordinateSpace::World));

            if (ActualDist > TractorBeamRadius)
                continue;

            //Behind ship item check, so that we don't attempt to needlessly go forwards
            if (OptDist <= 1.0)
            {
                Windows.Add(FItemWindow(Item, 0, 0, 0, ActualDist));
                continue;
            }

            float HalfWindow = Math::Sqrt(Math::Square(TractorBeamRadius) - Math::Square(ActualDist));
            float Entry = OptDist - HalfWindow;
            float Exit  = OptDist + HalfWindow;

            if (Exit < StartDistance || Entry > EndDistance)
                continue;

            Windows.Add(FItemWindow(Item, Entry, Exit, OptDist, ActualDist));
        }

        return Windows;
    }

    private TArray<FStopEvent> ClusterForMinimalPullTime(TArray<FItemWindow>& Windows)
    {
        TArray<FStopEvent> Stops;
        if (Windows.Num() == 0)
            return Stops;

        Windows.Sort();

        TArray<FItemWindow> ClusterItems; // accumulate windows, not actors
        float Lo = 0.0, Hi = 0.0;
        float LastOpt = 0.0;

        for (const FItemWindow& Win : Windows)
        {
            if (ClusterItems.Num() == 0)
            {
                Lo = Win.Entry;  Hi = Win.Exit;
                LastOpt = Win.OptDist;
            }
            else
            {
                float NewLo = Math::Max(Lo, Win.Entry);
                float NewHi = Math::Min(Hi, Win.Exit);

                bool bStillOverlaps = NewLo <= NewHi;
                bool bGapTooLarge = (Win.OptDist - LastOpt) > GameLogic::ClusterSplitGap * Math::Max(MaxSimultaneousPickups * 0.5, 1);

                if (!bStillOverlaps || bGapTooLarge)
                {
                    CommitCluster(ClusterItems, Lo, Hi, Stops);
                    ClusterItems.Empty();
                    Lo = Win.Entry;  Hi = Win.Exit;
                    LastOpt = Win.OptDist;
                }
                else
                {
                    Lo = NewLo;  Hi = NewHi;
                    LastOpt = Win.OptDist;
                }
            }

            ClusterItems.Add(Win); // keep the whole window, not just Win.Item
        }

        CommitCluster(ClusterItems, Lo, Hi, Stops);
        return Stops;
    }

    private void CommitCluster(const TArray<FItemWindow>& ClusterItems, float Lo, float Hi, TArray<FStopEvent>& OutStops)
    {
        if (ClusterItems.Num() == 0)
            return;

        float SumWeightedOpt = 0.0;
        float SumWeights = 0.0;

        for (const FItemWindow& Win : ClusterItems)
        {
            // No spline queries here anymore -- OptDist/ActualDist already computed
            // once, in ComputeReachableWindows.
            float Weight = 1.0 / Math::Max(Win.ActualDist - GameLogic::SnapCollectRadius, 1.0);
            SumWeightedOpt += Win.OptDist * Weight;
            SumWeights += Weight;
        }

        float WeightedMeanOpt = SumWeightedOpt / SumWeights;
        float ClampedStopDist = Math::Clamp(WeightedMeanOpt, Math::Max(Lo, StartDistance), Math::Min(Hi, EndDistance));

        FStopEvent NewStop;
        NewStop.StopDistance = ClampedStopDist;
        NewStop.StopLocation = PathSpline.GetLocationAtDistanceAlongSpline(NewStop.StopDistance, ESplineCoordinateSpace::World);

        // Only convert to actors at the very end, once the stop position is final
        NewStop.PendingItems.Reserve(ClusterItems.Num());
        for (const FItemWindow& Win : ClusterItems)
            NewStop.PendingItems.Add(Win.Item);

        OutStops.Add(NewStop);
    }

    private bool IsTooCloseToSplineEnd(const FStopEvent& Stop, float TotalSplineLength)
    {
        const float EndOfSplineTolerance = 10.0;
        return Stop.StopDistance >= TotalSplineLength - EndOfSplineTolerance;
    }

    UFUNCTION(BlueprintCallable, Category = "Pickup")
    void PlanCollectionStops(const TArray<AActor>& CandidateItems, bool& bImmediatePickup)
    {
        bImmediatePickup = false;
        CurrentTurnState.RemainingPlan.Empty();

        if (!HasPathDefined())
        {
            //Get all items in range add them to the queue
            bool bFoundItems = false;
            TArray<AActor> PendingItems;
            for (AActor Item : CandidateItems)
            {
                if (!IsValid(Item))
                    continue;

                float ItemDist = GetItemLocation(Item).Distance(GetOwner().ActorLocation);
                if (ItemDist <= TractorBeamRadius)
                {
                    CurrentTurnState.BeamQueue.Add(Item);
                    PendingItems.Add(Item);
                    bFoundItems = true;
                }
            }

            if (bFoundItems)
            {
                CurrentTurnState.RemainingPlan.Add(FStopEvent(0, GetOwner().ActorLocation, PendingItems));
                bImmediatePickup = true;
                return;
            }
        
        }

        if (CandidateItems.Num() > 0 && PathSpline != nullptr)
        {
            float SplineLength = PathSpline.GetSplineLength();
            TArray<FItemWindow> PotentialStops = ComputeReachableWindows(CandidateItems);
            TArray<FStopEvent> Stops = ClusterForMinimalPullTime(PotentialStops);

            for (FStopEvent& Stop : Stops)
            {
                
                //if (IsTooCloseToSplineEnd(Stop, SplineLength))
                    //continue;

                //Might not even be needed
                //UGameUtility::SortActorsOnDistance(Stop.PendingItems, Stop.StopLocation);
                CurrentTurnState.RemainingPlan.Add(Stop);
            }
        }

        if (CurrentTurnState.BeamQueue.Num() > 0 || CurrentTurnState.ActiveBeams.Num() > 0)
         {
            bImmediatePickup = true;
        }
        else if (CurrentTurnState.RemainingPlan.Num() > 0)
        {
            const float CurrentShipDist = GetShipSplineDist();
            const float FirstStopDist = CurrentTurnState.RemainingPlan[0].StopDistance;
            const float ImmediatePickupTolerance = 5.0;
            bImmediatePickup = (FirstStopDist <= CurrentShipDist + ImmediatePickupTolerance);
        }
    }

    UFUNCTION(BlueprintPure, Category = "Pickup")
    TArray<AActor> GetPickupTargets() const
    {
        return PickupTargets;
    }

    // ==================================================================
    // Reactive event handlers
    // ==================================================================

    UFUNCTION()
    private void HandleItemPickedUp(AActor LootObject, FGameItem Item)
    {
        if (LootObject == nullptr)
            return;

        UnregisterTarget(LootObject, false);
        OnItemCollected.Broadcast(LootObject, Item);
        TRS.GameObjects.Remove(Cast<AGameObject>(LootObject));
        //TODO: Inventory transfer functionality
        LootObject.DestroyActor();

        if (IsStoppedForPickup() && CurrentTurnState.ActiveBeams.Num() == 0 && CurrentTurnState.BeamQueue.Num() == 0)
        {
            ResumeFromPickup();
        }
    }

    UFUNCTION()
    private void HandleItemDestroyed(AActor DestroyedActor)
    {
        if (DestroyedActor == nullptr)
            return;

        ULootComponent PC = DestroyedActor.GetComponentByClass(ULootComponent);
        if (PC != nullptr)
        {
            PC.ReleasePullerClaim(Owner);
            PC.OnItemPickedUp.UnbindObject(this);
        }

        PickupTargets.Remove(DestroyedActor);

        if (IsStoppedForPickup() && CurrentTurnState.ActiveBeams.Num() == 0 && CurrentTurnState.BeamQueue.Num() == 0)
        {
            ResumeFromPickup();
        }
    }

    // ==================================================================
    // Private helpers
    // ==================================================================

    private void TickPickup(float DeltaTime)
    {
        const FVector ShipLoc = Owner.ActorLocation;

        // 1. Initial configuration when a planned stop is hit and beams are clean
        if (CurrentTurnState.ActiveBeams.Num() == 0 && CurrentTurnState.BeamQueue.Num() == 0)
        {
            if (CurrentTurnState.RemainingPlan.Num() > 0)
            {
                ExecuteNextStop(); // Transfers the pre-sorted items to CurrentTurnState.BeamQueue
            }
            else
            {
                ResumeFromPickup();
                return;
            }
        }

        // 2. Dynamic Slot Maintenance: Fill available beam slots
        while (CurrentTurnState.ActiveBeams.Num() < MaxSimultaneousPickups && CurrentTurnState.BeamQueue.Num() > 0)
        {
            AActor CandidateItem = CurrentTurnState.BeamQueue[0];
            CurrentTurnState.BeamQueue.RemoveAt(0);

            if (CandidateItem == nullptr) continue;

            ULootComponent PickupComp = CandidateItem.GetComponentByClass(ULootComponent);
            if (PickupComp != nullptr && PickupComp.bCanBePickedUp && !PickupComp.IsCollected())
            {
                float Dist = GetItemLocation(CandidateItem).Distance(ShipLoc);
                float Score = (Dist > 0.1) ? (TractorBeamPullSpeed / (Dist * Dist)) : TractorBeamPullSpeed;


                if (PickupComp.TryClaimAsPuller(Owner, Score))
                {
                    int32 TargetSlotIndex = 0;
                    TArray<int32> TakenSlots;
                    for (const FBeamState& B : CurrentTurnState.ActiveBeams)
                        TakenSlots.Add(B.BeamIndex);

                    while (TakenSlots.Contains(TargetSlotIndex))
                    {
                        TargetSlotIndex++;
                    }

                    LaunchBeam(CandidateItem, TargetSlotIndex);
                }
                else
                {
                    PickupComp.ReleasePullerClaim(Owner);
                }
            }
        }

        // 3. Process Active Concurrently Claimed Beams
        for (int32 i = CurrentTurnState.ActiveBeams.Num() - 1; i >= 0; i--)
        {
            FBeamState& Beam = CurrentTurnState.ActiveBeams[i];

            if (!IsValid(Beam.Item))
            {
                CurrentTurnState.ActiveBeams.RemoveAt(i);
                continue;
            }

            ULootComponent PickupComp = Beam.Item.GetComponentByClass(ULootComponent);
            if (PickupComp == nullptr || PickupComp.IsCollected() || !PickupComp.bCanBePickedUp)
            {
                if (PickupComp != nullptr)
                    PickupComp.ReleasePullerClaim(Owner);
                CurrentTurnState.ActiveBeams.RemoveAt(i);
                continue;
            }

            bool bCollected = PickupComp.UpdatePullMovement(Owner, ShipLoc, TractorBeamPullSpeed, DeltaTime);

            if (bCollected)
            {
                PickupComp.ReleasePullerClaim(Owner);
                CurrentTurnState.ActiveBeams.RemoveAt(i);
            }
        }

        // End stop criteria check
        if (CurrentTurnState.ActiveBeams.Num() == 0 && CurrentTurnState.BeamQueue.Num() == 0)
        {
            ResumeFromPickup();
        }
    }

    private void ExecuteNextStop()
    {
        if (CurrentTurnState.RemainingPlan.Num() == 0) return;

        FStopEvent NextStop = CurrentTurnState.RemainingPlan[0];
        CurrentTurnState.RemainingPlan.RemoveAt(0);

        // Stage all planned items for this stop into the tracking queue
        CurrentTurnState.BeamQueue = NextStop.PendingItems;
        CurrentTurnState.ActiveBeams.Empty();
    }

    private void UnregisterTarget(AActor ItemActor, const bool bReleaseClaim)
    {
        if (ItemActor == nullptr)
            return;

        ULootComponent PC = ItemActor.GetComponentByClass(ULootComponent);
        if (PC != nullptr)
        {
            if (bReleaseClaim)
            {
                PC.ReleasePullerClaim(Owner);
                for (int32 i = CurrentTurnState.ActiveBeams.Num() - 1; i >= 0; i--)
                {
                    if (CurrentTurnState.ActiveBeams[i].Item == ItemActor)
                    {
                        CurrentTurnState.ActiveBeams.RemoveAt(i);
                    }
                }
                if (CurrentTurnState.BeamQueue.Contains(ItemActor))
                {
                    CurrentTurnState.BeamQueue.Remove(ItemActor);
                }
            }
            PC.OnItemPickedUp.UnbindObject(this);
        }

        ItemActor.OnDestroyed.UnbindObject(this);
        PickupTargets.Remove(ItemActor);
    }

    private void LaunchBeam(AActor Item, int32 BeamIndex)
    {
        if (Item == nullptr) return;

        FBeamState NewBeam;
        NewBeam.Item = Item;
        NewBeam.BeamIndex = BeamIndex;

        CurrentTurnState.ActiveBeams.Add(NewBeam);
    }

    private float GetShipSplineDist() const
    {
        if (Owner == nullptr || PathSpline == nullptr)
            return -1.0;

        const FVector Closest = PathSpline.FindLocationClosestToWorldLocation(
            Owner.ActorLocation, ESplineCoordinateSpace::World);
        return PathSpline.GetDistanceAlongSplineAtLocation(Closest, ESplineCoordinateSpace::World);
    }

    private float GetClosestSplineDist(const FVector& WorldLocation) const
    {
        if (PathSpline == nullptr)
            return -1.0;

        const FVector Closest = PathSpline.FindLocationClosestToWorldLocation(
            WorldLocation, ESplineCoordinateSpace::World);
        return PathSpline.GetDistanceAlongSplineAtLocation(Closest, ESplineCoordinateSpace::World);
    }

    //attempt to fix
    private void PadSplineToFormula(int&out AnchorIdx)
    {
        int CurrentCount = PathSpline.GetNumberOfSplinePoints();
        int DummyCount = (((1 - CurrentCount) % 3) + 3) % 3;
        if (DummyCount <= 0)
            return;

        FVector AnchorLoc    = PathSpline.GetLocationAtSplinePoint(AnchorIdx, ESplineCoordinateSpace::World);
        FVector AnchorArrive = PathSpline.GetArriveTangentAtSplinePoint(AnchorIdx, ESplineCoordinateSpace::World);

        PathSpline.RemoveSplinePoint(AnchorIdx, false);

        for (int32 i = 0; i < DummyCount; i++)
        {
            PathSpline.AddSplinePoint(AnchorLoc, ESplineCoordinateSpace::World, false);
            int32 NewIdx = PathSpline.GetNumberOfSplinePoints() - 1;
            PathSpline.SetSplinePointType(NewIdx, ESplinePointType::Linear, false);
            //PathSpline.SetTangentsAtSplinePoint(NewIdx, FVector::ZeroVector, FVector::ZeroVector, ESplineCoordinateSpace::World, false);
        }

        PathSpline.AddSplinePoint(AnchorLoc, ESplineCoordinateSpace::World, false);
        AnchorIdx = PathSpline.GetNumberOfSplinePoints() - 1;
        PathSpline.SetSplinePointType(AnchorIdx, ESplinePointType::Linear, false);
        //PathSpline.SetTangentsAtSplinePoint(AnchorIdx, AnchorArrive, FVector::ZeroVector, ESplineCoordinateSpace::World, false);

        PathSpline.UpdateSpline();
    }
}
