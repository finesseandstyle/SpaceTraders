// SScrollArrowListView.h
#pragma once

#include "CoreMinimal.h"
#include "Widgets/Layout/SScrollBar.h"
#include "Widgets/SBoxPanel.h"
#include "Widgets/Views/SListView.h"
#include "SScrollArrowBar.h"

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

	void SetArrowSettings(const FScrollArrowBarSettings& InSettings)
	{
		bIgnoreAnimationWhileDragging = InSettings.bIgnoreScrollAnimationWhileDragging;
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

	/** Thumb grabbed / released. */
	void HandleThumbDrag(bool bDragging)
	{
		// Grabbing the thumb while the items are still gliding towards an earlier target cancels that glide:
		// the items jump to where the thumb already is, so the drag starts from a calm state.
		if (bDragging && ShouldScrollBarFollowTarget())
		{
			this->CurrentScrollOffset = this->GetTargetScrollOffset();
			this->RequestLayoutRefresh();
		}
	}

	/** User dragged the scroll bar thumb. */
	void HandleScrollBarDragged(float InScrollOffsetFraction)
	{
		// Regular list behaviour: sets the desired scroll offset.
		this->ScrollBar_OnUserScrolled(InScrollOffsetFraction);

		if (bIgnoreAnimationWhileDragging && this->bEnableAnimatedScrolling)
		{
			// Skip the interpolation: show the dragged position right away, so the list stays glued to the thumb.
			this->CurrentScrollOffset = this->GetTargetScrollOffset();
			this->RequestLayoutRefresh();
		}
	}

	/** Offsets are in items, same unit as SetScrollOffset / GetScrollOffset. The list clamps the far end. */
	void HandleArrowScroll(float DeltaInItems)
	{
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
	bool bIgnoreAnimationWhileDragging = true;
	bool bScrollBarFollowsTarget = false;
};
