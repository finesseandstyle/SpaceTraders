// SScrollArrowBar.h
#pragma once

#include "CoreMinimal.h"
#include "Sound/SlateSound.h"
#include "Styling/ISlateStyle.h"
#include "Styling/SlateTypes.h"
#include "Styling/SlateWidgetStyleAsset.h" // SLATE_STYLE_ARGUMENT needs USlateWidgetStyleAsset to be complete
#include "Types/SlateEnums.h"
#include "Widgets/Layout/SScrollBar.h"
#include "Widgets/DeclarativeSyntaxSupport.h"
#include "Widgets/SCompoundWidget.h"
#include "ScrollArrowButtonStyle.h"
#include "ScrollArrowDefaultTextures.h" // EScrollArrowDirection

class SBorder;
class SBox;
class SButton;
class SImage;

/** Plain-C++ mirror of everything the designer can configure; pushed into the Slate widget. */
struct FScrollArrowBarSettings
{
	FScrollArrowBarSettings()
	{
		SideBarBackground.DrawAs = ESlateBrushDrawType::NoDrawType; // invisible unless the user opts in
	}

	/** Show the two arrow buttons. When off, the scroll bar fills the whole sidebar. */
	bool bShowArrowButtons = true;

	/** Keep the arrow bar on screen (buttons greyed out, track hidden) when nothing can scroll. */
	bool bAlwaysShowScrollBar = false;

	/** Grey out an arrow once its end of the list has been reached. */
	bool bDisableArrowsAtLimits = true;

	/** Items scrolled by a single click. */
	float ClickScrollAmount = 1.0f;

	/** Seconds the button must be held before it starts repeating (Windows-style repeat delay). */
	float HoldRepeatDelay = 0.5f;

	/** Items per second scrolled while the button is held past the repeat delay. */
	float HoldScrollSpeed = 12.0f;

	/**
	 * While the scroll bar thumb is being dragged, jump straight to the dragged position instead of
	 * interpolating (only matters when the list has "Enable Scroll Animation" on).
	 * Consumed by SScrollArrowListView, not by the bar itself.
	 */
	bool bIgnoreScrollAnimationWhileDragging = true;

	/**
	 * With scroll animation on, show the scroll bar thumb at the position the list is scrolling TO
	 * (instantly) while the items glide there. Consumed by SScrollArrowListView.
	 */
	bool bScrollBarFollowsTarget = false;

	/** Played when the scroll bar thumb starts / stops being dragged. */
	FSlateSound ThumbDragStartSound;
	FSlateSound ThumbDragEndSound;

	/** Drawn behind the whole sidebar (arrows + scroll bar) whenever the sidebar is visible. */
	FSlateBrush SideBarBackground;

	/** Spacing around the whole sidebar, outside the background. */
	FMargin SideBarPadding = FMargin(0.0f);

	FScrollArrowButtonStyle StartButtonStyle;
	FScrollArrowButtonStyle EndButtonStyle;
};

/** Asks the list to scroll by a (signed) number of items. */
DECLARE_DELEGATE_OneParam(FOnScrollArrowScroll, float /*DeltaInItems*/);

/** Called when the scroll bar thumb is grabbed (true) or released (false). */
DECLARE_DELEGATE_OneParam(FOnScrollArrowThumbDrag, bool /*bDragging*/);

/**
 * SScrollBar that reports thumb grabs / releases from its own mouse events, so nobody has to poll
 * IsScrolling() every frame.
 */
class SScrollArrowScrollBar : public SScrollBar
{
public:
	void SetOnThumbDragChanged(const FOnScrollArrowThumbDrag& InDelegate) { OnThumbDragChanged = InDelegate; }

	virtual FReply OnMouseButtonDown(const FGeometry& MyGeometry, const FPointerEvent& MouseEvent) override;
	virtual FReply OnMouseButtonUp(const FGeometry& MyGeometry, const FPointerEvent& MouseEvent) override;
	virtual void OnMouseCaptureLost(const FCaptureLostEvent& CaptureLostEvent) override;

private:
	void RefreshDragState();

	FOnScrollArrowThumbDrag OnThumbDragChanged;
	bool bWasDragging = false;
};

/**
 * The "sidebar": [Start arrow] [ SScrollBar ] [End arrow]  (stacked vertically, or side by side
 * when horizontal), on top of an optional background brush and inside an optional padding.
 *
 * With the arrow buttons turned off only the scroll bar remains and it fills the whole sidebar
 * (background, padding, always-show and thickness all keep working).
 *
 * The bar is exactly "Scroll Bar Style -> Thickness" wide (tall when horizontal): the arrows, the
 * track and the background all share that size, so nothing shifts when the thumb appears. The
 * arrows' length along the scroll axis is set per button style (ButtonLength).
 *
 * The inner SScrollBar is handed to the list view as its ExternalScrollbar, so the list drives the
 * thumb and handles dragging exactly like the stock scroll bar does.
 */
class SScrollArrowBar : public SCompoundWidget
{
public:
	SLATE_BEGIN_ARGS(SScrollArrowBar)
		: _Orientation(Orient_Vertical)
		, _ScrollBarStyle(nullptr)
		, _ScrollBarPadding(FMargin(2.0f))
		, _ScrollbarVisibility(EVisibility::Visible)
	{}
		SLATE_ARGUMENT(EOrientation, Orientation)
		SLATE_STYLE_ARGUMENT(FScrollBarStyle, ScrollBarStyle)
		/** Padding handed to the inner SScrollBar (the list's own "Scroll Bar Padding"). */
		SLATE_ARGUMENT(FMargin, ScrollBarPadding)
		/** The list's own "Scrollbar Visibility" setting (Collapsed / Hidden hides the whole bar). */
		SLATE_ATTRIBUTE(EVisibility, ScrollbarVisibility)
		SLATE_EVENT(FOnScrollArrowScroll, OnScroll)
		/** Thumb grabbed / released (also plays the thumb drag sounds). */
		SLATE_EVENT(FOnScrollArrowThumbDrag, OnThumbDrag)
	SLATE_END_ARGS()

	void Construct(const FArguments& InArgs);

	/** The scroll bar to give to the list view (SListView::FArguments::ExternalScrollbar). */
	TSharedRef<SScrollBar> GetScrollBar() const { return ScrollBar.ToSharedRef(); }

	void SetSettings(const FScrollArrowBarSettings& InSettings);


private:
	// Visibility / state bindings
	EVisibility GetBarVisibility() const;
	EVisibility GetTrackVisibility() const;
	FOptionalSize GetBarThickness() const;
	bool CanScrollInDirection(bool bTowardsEnd) const;
	bool IsArrowEnabled(bool bIsEnd) const;

	bool IsStartEnabled() const { return IsArrowEnabled(false); }
	bool IsEndEnabled() const { return IsArrowEnabled(true); }

	FOptionalSize GetGlyphSize(bool bIsEnd) const;
	FOptionalSize GetStartGlyphSize() const { return GetGlyphSize(false); }
	FOptionalSize GetEndGlyphSize() const { return GetGlyphSize(true); }

	FSlateColor GetArrowTint(bool bIsEnd) const;
	FSlateColor GetStartArrowTint() const { return GetArrowTint(false); }
	FSlateColor GetEndArrowTint() const { return GetArrowTint(true); }

	// Press / hold handling
	void HandleStartPressed() { BeginHold(false); }
	void HandleEndPressed() { BeginHold(true); }
	void HandleStartReleased() { EndHold(); }
	void HandleEndReleased() { EndHold(); }

	void BeginHold(bool bTowardsEnd);
	void EndHold();
	void StopHoldTimer();
	EActiveTimerReturnType HandleHoldTimer(double InCurrentTime, float InDeltaTime);

	// Construction helpers
	EScrollArrowDirection GetDirection(bool bIsEnd) const;
	TSharedRef<SWidget> MakeArrowButton(bool bIsEnd);
	void ApplyStyles();
	void ConfigureButton(const TSharedPtr<SButton>& Button, const TSharedPtr<SBox>& SizeBox, const TSharedPtr<SImage>& Glyph,
		FButtonStyle& SlateStyle, FSlateBrush& ArrowBrush, const FScrollArrowButtonStyle& Style, EScrollArrowDirection Direction) const;

private:
	EOrientation Orientation = Orient_Vertical;
	FOnScrollArrowScroll OnScroll;
	TAttribute<EVisibility> UserScrollbarVisibility;
	const FScrollBarStyle* BarStyle = nullptr;
	FScrollArrowBarSettings Settings;

	TSharedPtr<SBorder> BackgroundBorder;
	TSharedPtr<SScrollArrowScrollBar> ScrollBar;
	FOnScrollArrowThumbDrag OnThumbDrag;

	TSharedPtr<SButton> StartButton;
	TSharedPtr<SButton> EndButton;
	TSharedPtr<SBox> StartSizeBox;
	TSharedPtr<SBox> EndSizeBox;

	// Built-in arrow shown on top of the button square (only when no custom textures are used).
	TSharedPtr<SImage> StartGlyph;
	TSharedPtr<SImage> EndGlyph;

	// Owned here so the widgets can keep stable pointers to them.
	FButtonStyle StartSlateStyle;
	FButtonStyle EndSlateStyle;
	FSlateBrush StartArrowBrush;
	FSlateBrush EndArrowBrush;

	void HandleThumbDragChanged(bool bDragging);

	// Hold-to-repeat state
	int32 HeldDirection = 0; // -1 = towards start, +1 = towards end, 0 = idle
	float HeldTime = 0.0f;
	TWeakPtr<FActiveTimerHandle> HoldTimerHandle;
};
