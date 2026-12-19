// SScrollArrowListView.h
#pragma once

#include "CoreMinimal.h"
#include "Widgets/Layout/SScrollBar.h"
#include "Widgets/SBoxPanel.h"
#include "Widgets/Views/SListView.h"
#include "SScrollArrowBar.h"

/** Reports the list's displayed scroll offset (in items) whenever it changes. */
DECLARE_DELEGATE_OneParam(FOnScrollArrowOffsetChanged, float /*ItemOffset*/);

/**
 * SListView that swaps its built-in scroll bar for an SScrollArrowBar (scroll bar + two arrow buttons).
 *
 * Used as the ListViewT template argument of UListView::ConstructListView<>(), which is Epic's
 * supported hook for custom SListView subclasses.
 */
template <typename ItemType>
class SScrollArrowListView : public SListView<ItemType>
{
public:
	void Construct(const typename SListView<ItemType>::FArguments& InArgs)
	{
		const EOrientation ListOrientation = InArgs._Orientation;

		SAssignNew(ArrowBar, SScrollArrowBar)
			.Orientation(ListOrientation)
			.ScrollBarStyle(InArgs._ScrollBarStyle)        // the list's own "Scroll Bar Style"
			.ScrollBarPadding(InArgs._ScrollBarPadding)    // the list's own scroll bar padding
			.ScrollbarVisibility(InArgs._ScrollbarVisibility)
			.OnScroll(this, &SScrollArrowListView::HandleArrowScroll)
			.OnThumbDrag(this, &SScrollArrowListView::HandleThumbDrag);

		// Hand our scroll bar to the list; it will drive the thumb and react to dragging.
		typename SListView<ItemType>::FArguments ListArgs(InArgs);
		ListArgs._ExternalScrollbar = ArrowBar->GetScrollBar();
		SListView<ItemType>::Construct(ListArgs);

		// The list just bound its own handler to the scroll bar. Re-bind through ours so that we can
		// skip the scroll animation while the thumb is dragged.
		ArrowBar->GetScrollBar()->SetOnUserScrolled(
			FOnUserScrolled::CreateSP(this, &SScrollArrowListView::HandleScrollBarDragged));

		// With an external scroll bar the list only contains the item panel. Put the bar next to it.
		const TSharedRef<SWidget> ListContent = this->ChildSlot.GetWidget();

		if (ListOrientation == Orient_Vertical)
		{
			this->ChildSlot
			[
				SNew(SHorizontalBox)
				+ SHorizontalBox::Slot().FillWidth(1.0f)[ ListContent ]
				+ SHorizontalBox::Slot().AutoWidth()[ ArrowBar.ToSharedRef() ]
			];
		}
		else
		{
			this->ChildSlot
			[
				SNew(SVerticalBox)
				+ SVerticalBox::Slot().FillHeight(1.0f)[ ListContent ]
				+ SVerticalBox::Slot().AutoHeight()[ ArrowBar.ToSharedRef() ]
			];
		}
	}

	/**
	 * Largest offset (in items) the list can really be scrolled to; 0 when nothing can scroll.
	 * Derived from the same scroll bar state that enables / disables the arrow buttons, and valid
	 * whether or not the arrow buttons are shown.
	 */
	double GetMaxScrollOffsetInItems() const
	{
		if (!ArrowBar.IsValid() || !ArrowBar->GetScrollBar()->IsNeeded())
		{
			return 0.0;
		}
		return FMath::Max(0.0, (1.0 - GetThumbFraction()) * static_cast<double>(this->GetNumItemsBeingObserved()));
	}

	/** Called from Tick, but only when the displayed offset actually changed (scrolling, animation steps, ...). */
	void SetOnDisplayedOffsetChanged(const FOnScrollArrowOffsetChanged& InDelegate)
	{
		OnDisplayedOffsetChanged = InDelegate;
		LastReportedOffset = TNumericLimits<double>::Lowest(); // report the current position again
	}

	/** Cheap path for animating the sidebar opacity every frame. */
	void SetSideBarOpacity(float InOpacity)
	{
		if (ArrowBar.IsValid())
		{
			ArrowBar->SetOpacity(InOpacity);
		}
	}

	void SetArrowSettings(const FScrollArrowBarSettings& InSettings)
	{
		bScrollBarFollowsTarget = InSettings.bScrollBarFollowsTarget;

		if (ArrowBar.IsValid())
		{
			ArrowBar->SetSettings(InSettings);
		}
	}

	virtual void Tick(const FGeometry& AllottedGeometry, const double InCurrentTime, const float InDeltaTime) override
	{
		SListView<ItemType>::Tick(AllottedGeometry, InCurrentTime, InDeltaTime);

		// The list has just pushed its *displayed* (animated) offset into the scroll bar. Replace it with
		// the target offset so the thumb is already where the items are heading.
		if (ShouldScrollBarFollowTarget())
		{
			PushTargetOffsetToScrollBar();
		}

		// Let the owner know when the displayed position moved. This is a single compare per tick and is
		// the one place that sees every kind of movement, including each step of a scroll animation.
		if (OnDisplayedOffsetChanged.IsBound() && !FMath::IsNearlyEqual(this->CurrentScrollOffset, LastReportedOffset))
		{
			LastReportedOffset = this->CurrentScrollOffset;
			OnDisplayedOffsetChanged.Execute(static_cast<float>(LastReportedOffset));
		}
	}
	
	bool ShouldKeepVisible() const
	{
		if (ArrowBar->GetScrollBar()->IsScrolling())
		{
			return true;
		}

		return this->IsHovered();
	}

private:
	bool ShouldScrollBarFollowTarget() const
	{
		return bScrollBarFollowsTarget && this->bEnableAnimatedScrolling && ArrowBar.IsValid();
	}

	/** Thumb size as a fraction of the track, derived from the bar's own state. */
	float GetThumbFraction() const
	{
		const TSharedRef<SScrollBar> Bar = ArrowBar->GetScrollBar();
		return FMath::Clamp(1.0f - Bar->DistanceFromTop() - Bar->DistanceFromBottom(), 0.0f, 1.0f);
	}

	void PushTargetOffsetToScrollBar()
	{
		const TSharedRef<SScrollBar> Bar = ArrowBar->GetScrollBar();
		const int32 NumItems = this->GetNumItemsBeingObserved();
		if (NumItems <= 0 || !Bar->IsNeeded())
		{
			return;
		}

		const float Thumb = GetThumbFraction();
		const float MaxOffsetFraction = FMath::Max(0.0f, 1.0f - Thumb);
		const float TargetFraction = FMath::Clamp(
			static_cast<float>(this->GetTargetScrollOffset() / static_cast<double>(NumItems)), 0.0f, MaxOffsetFraction);

		Bar->SetState(TargetFraction, Thumb);
	}

	/**
	 * Makes the displayed offset equal to the target, cancelling any running animation.
	 * The target is clamped to the real scroll range first: dragging the thumb past the end can ask for an
	 * offset beyond it, and showing that for a frame before the list clamps it back makes the position
	 * (and the scroll sound, which counts items passed) flip back and forth at the ends.
	 */
	void SnapDisplayedOffsetToTarget()
	{
		double Target = this->GetTargetScrollOffset();

		if (ArrowBar->GetScrollBar()->IsNeeded())
		{
			const double MaxOffset = FMath::Max(0.0, (1.0 - GetThumbFraction()) * static_cast<double>(this->GetNumItemsBeingObserved()));
			Target = FMath::Clamp(Target, 0.0, MaxOffset);
		}

		this->CurrentScrollOffset = Target;
		this->RequestLayoutRefresh();
	}

	/** Thumb grabbed / released. */
	void HandleThumbDrag(bool bDragging)
	{
		// Right-click drag scrolling keeps coasting after release (inertia). Grabbing the thumb takes over:
		// stop the coasting, otherwise it keeps pushing the list while the thumb is being dragged.
		if (bDragging)
		{
			this->EndInertialScrolling(true);
		}

		// Grabbing the thumb while the items are still gliding towards an earlier target cancels that glide:
		// the items jump to where the thumb already is, so the drag starts from a calm state.
		if (bDragging && ShouldScrollBarFollowTarget())
		{
			SnapDisplayedOffsetToTarget();
		}
	}

	/** User dragged the scroll bar thumb. */
	void HandleScrollBarDragged(float InScrollOffsetFraction)
	{
		// The thumb is in charge now; make sure no coasting from an earlier right-click drag fights it.
		this->EndInertialScrolling(true);

		// Regular list behaviour: sets the desired scroll offset.
		this->ScrollBar_OnUserScrolled(InScrollOffsetFraction);
	}

	/** Offsets are in items, same unit as SetScrollOffset / GetScrollOffset. The list clamps the far end. */
	void HandleArrowScroll(float DeltaInItems)
	{
		// Same for the arrow buttons: they take over from any coasting.
		this->EndInertialScrolling(true);

		if (ShouldScrollBarFollowTarget())
		{
			// Build on where the list is heading, not on where the animation currently is, so a held
			// button runs ahead of the items at the configured speed. The far end is clamped here
			// because the target (unlike the displayed offset) could otherwise run past the end.
			const double Target = this->GetTargetScrollOffset() + static_cast<double>(DeltaInItems);
			const double MaxOffset = FMath::Max(0.0, (1.0 - GetThumbFraction()) * static_cast<double>(this->GetNumItemsBeingObserved()));
			this->SetScrollOffset(static_cast<float>(FMath::Clamp(Target, 0.0, MaxOffset)));
			return;
		}

		const float NewOffset = FMath::Max(0.0f, this->GetScrollOffset() + DeltaInItems);
		this->SetScrollOffset(NewOffset);
	}

	TSharedPtr<SScrollArrowBar> ArrowBar;
	bool bScrollBarFollowsTarget = false;

	FOnScrollArrowOffsetChanged OnDisplayedOffsetChanged;
	double LastReportedOffset = TNumericLimits<double>::Lowest();
};
