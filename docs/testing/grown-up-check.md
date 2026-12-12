# Grown-up check: press and hold, and the VoiceOver alternative (manual checks)

The rules (hold time, unlock window, expiry, open-ended unlock, Lock, the wording of the
durations) have unit tests in MWPKit: `GrownUpGateTests`. The Family tab's hold (including a
release before 2 seconds, and a hold away from the card) and Lock are covered by
`SmokeTests.testGrownUpHoldUnlocksFamilyAndLockLocksAgain`; that the page still scrolls, locked
and unlocked, by `SmokeTests.testFamilyScrollsToDownloadsLockedAndUnlocked`. This run checks what they can't:
VoiceOver, Switch Control and Reduce Motion on a device.

The check is a `GrownUpGate` (MWPKit) plus `.grownUpHold($gate, copy:, onUnlocked:)` in
`App/Sources/Views/GrownUpCheck.swift`, which gives a screen the hold, the VoiceOver / Switch
Control action and the announcements. The press itself is taken by the card (or the kid lock
corner) through `grownUpHoldTarget()`, which uses `onLongPressGesture` with a small
`maximumDistance`; the modifier puts no gesture on the page, so a scroll view's content is never
held back. The kid lock corner uses `grownUpHoldTarget(fingers: 2)`: a
recognizer over it (SwiftUI has no multi-touch long press) that drives the
same hooks, so the line, the gate, the announcements and `onUnlocked` are the same; only leaving
kid mode takes two fingers. The recognizer (`GrownUpHoldRecognizer`, fingers may land at any
moment) only forwards touches to `GrownUpHoldTracker` in MWPKit, which holds the decisions.
`GrownUpCard` is a presentation of the state (lock icon,
wording, Lock) and `GrownUpProgressLine` the progress; a screen can draw its own from the
`\.grownUpHold` environment value. Each guarded thing owns its own gate. Family (2 seconds to hold, 5
minutes unlocked), kid mode's lock corner and the "kid mode was removed" notice use it.

## Press and hold

1. Family tab: press and hold the "For grown-ups" card. After a third of a second a line fills
   along its bottom; a tap shows nothing. Let go early: the line disappears and nothing unlocks.
   Holding elsewhere on the page does nothing.
2. Swipe up to scroll the page, starting on the card and starting elsewhere, locked and
   unlocked, at the largest text size: it scrolls to Downloads every time, and the line does
   not show for a swipe.
3. Hold the card for 2 seconds: the card reads "Changes unlocked" and the haptic taps. It locks again
   after 5 minutes or with **Lock**. While unlocked, holding shows no line.
4. With **Reduce Motion** on, the line fills in steps instead of continuously, and unlocking
   and locking fade instead of springing.

## VoiceOver and Switch Control

1. VoiceOver on, Family tab: the locked card is one element, "For grown-ups, Press and hold here
   for 2 seconds to make changes", and **Unlock changes** is in its actions (Actions rotor; for
   Switch Control, the item's menu). The card offers it itself; the page container carries it
   too, so check the action is listed once on the card, not twice, and that it is not offered
   while unlocked.
2. Choosing it asks "Unlock changes?" ("Only a grown-up should do this. It stays unlocked for 5
   minutes."). **Cancel** leaves it locked. **Unlock** unlocks and VoiceOver says "Changes
   unlocked".
3. Unlocked, the card's **Lock** button is reachable; locking says "Changes locked".
4. Leave it unlocked for 5 minutes (or wait it out): at that moment the card, the rows and the
   buttons below lock together and VoiceOver says "Changes locked".
