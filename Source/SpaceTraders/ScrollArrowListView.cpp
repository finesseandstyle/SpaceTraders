// ScrollArrowListView.cpp
#include "ScrollArrowListView.h"

#include "Framework/Application/SlateApplication.h"
#include "HAL/PlatformTime.h"

UScrollArrowListView::UScrollArrowListView(const FObjectInitializer& ObjectInitializer)
	: Super(ObjectInitializer)
{
	// Invisible by default; the user opts in by picking a brush.
	SideBarBackground.DrawAs = ESlateBrushDrawType::NoDrawType;
}

TSharedRef<STableViewBase> UScrollArrowListView::RebuildListWidget()
{
	// Item based scroll position, reported whenever the displayed offset changes (any input method).
	// (Native event; BP_OnListViewScrolled is a protected Blueprint-only property.)
	OnListViewScrolled().RemoveAll(this);
	OnListViewScrolled().AddUObject(this, &UScrollArrowListView::HandleListViewScrolled);
	LastScrollSoundItemIndex = INDEX_NONE;

	// ConstructListView<> is UListView's hook for custom SListView subclasses; it wires up all the
	// usual UMG list behaviour (entry generation, selection, drag & drop, ...) onto our widget.
	TSharedRef<SScrollArrowListView<UObject*>> NewListView = ConstructListView<SScrollArrowListView>();
	MyArrowListView = NewListView;

	ApplyArrowSettings();
	return NewListView;
}

void UScrollArrowListView::HandleListViewScrolled(float ItemOffset, float DistanceRemaining)
{
	// Only movement inside the real scroll range counts as "passing items". Anything beyond either end
	// (overscroll, the thumb pushed past the end, springing back) is clamped away, so at the ends the
	// index cannot flip back and forth. This is the same range that enables / disables the arrow
	// buttons, so it also works with the arrow buttons turned off.
	float ClampedOffset = FMath::Max(0.0f, ItemOffset);
	if (const TSharedPtr<SScrollArrowListView<UObject*>> ArrowList = MyArrowListView.Pin())
	{
		ClampedOffset = FMath::Min(ClampedOffset, static_cast<float>(ArrowList->GetMaxScrollOffsetInItems()));
	}
	else if (DistanceRemaining < 0.0f)
	{
		ClampedOffset = FMath::Max(0.0f, ClampedOffset + DistanceRemaining);
	}

	const int32 ItemIndex = FMath::FloorToInt(ClampedOffset);

	// The first report only records where we are, so filling / opening the list is silent.
	if (LastScrollSoundItemIndex == INDEX_NONE)
	{
		LastScrollSoundItemIndex = ItemIndex;
		return;
	}

	// Still within the same item: nothing was passed.
	if (ItemIndex == LastScrollSoundItemIndex)
	{
		return;
	}
	LastScrollSoundItemIndex = ItemIndex;

	if (IsDesignTime() || ScrollTickSound.GetResourceObject() == nullptr || !FSlateApplication::IsInitialized())
	{
		return;
	}

	const double Now = FPlatformTime::Seconds();
	if (Now - LastScrollSoundTime < static_cast<double>(ScrollTickMinInterval))
	{
		return;
	}
	LastScrollSoundTime = Now;

	FSlateApplication::Get().PlaySound(ScrollTickSound);
}

void UScrollArrowListView::SynchronizeProperties()
{
	Super::SynchronizeProperties();
	ApplyArrowSettings();
}

void UScrollArrowListView::ReleaseSlateResources(bool bReleaseChildren)
{
	Super::ReleaseSlateResources(bReleaseChildren);
	MyArrowListView.Reset();
}

FScrollArrowBarSettings UScrollArrowListView::MakeSlateSettings() const
{
	FScrollArrowBarSettings Settings;
	Settings.bShowArrowButtons = bShowArrowButtons;
	Settings.bAlwaysShowScrollBar = bAlwaysShowScrollBar;
	Settings.bDisableArrowsAtLimits = bDisableArrowsAtScrollLimits;
	Settings.bIgnoreScrollAnimationWhileDragging = bIgnoreScrollAnimationWhenDragging;
	Settings.bScrollBarFollowsTarget = bScrollBarFollowsTarget;
	Settings.ClickScrollAmount = ClickScrollAmount;
	Settings.HoldRepeatDelay = HoldRepeatDelay;
	Settings.HoldScrollSpeed = HoldScrollSpeed;
	Settings.ThumbDragStartSound = ThumbDragStartSound;
	Settings.ThumbDragEndSound = ThumbDragEndSound;
	Settings.SideBarBackground = SideBarBackground;
	Settings.SideBarPadding = SideBarPadding;
	Settings.StartButtonStyle = StartButtonStyle;
	Settings.EndButtonStyle = bUseSameStyleForBothButtons ? StartButtonStyle : EndButtonStyle;
	return Settings;
}

void UScrollArrowListView::ApplyArrowSettings()
{
	if (const TSharedPtr<SScrollArrowListView<UObject*>> ArrowList = MyArrowListView.Pin())
	{
		ArrowList->SetArrowSettings(MakeSlateSettings());
	}
}

void UScrollArrowListView::SetShowArrowButtons(bool bInShowArrowButtons)
{
	bShowArrowButtons = bInShowArrowButtons;
	ApplyArrowSettings();
}

void UScrollArrowListView::SetAlwaysShowScrollBar(bool bInAlwaysShowScrollBar)
{
	bAlwaysShowScrollBar = bInAlwaysShowScrollBar;
	ApplyArrowSettings();
}

void UScrollArrowListView::SetSideBarBackground(const FSlateBrush& InBrush)
{
	SideBarBackground = InBrush;
	ApplyArrowSettings();
}

void UScrollArrowListView::SetSideBarPadding(const FMargin& InPadding)
{
	SideBarPadding = InPadding;
	ApplyArrowSettings();
}

void UScrollArrowListView::SetStartButtonStyle(const FScrollArrowButtonStyle& InStyle)
{
	StartButtonStyle = InStyle;
	ApplyArrowSettings();
}

void UScrollArrowListView::SetEndButtonStyle(const FScrollArrowButtonStyle& InStyle)
{
	EndButtonStyle = InStyle;
	ApplyArrowSettings();
}
