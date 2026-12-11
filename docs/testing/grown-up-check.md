# Grown-up check: press and hold, and the VoiceOver alternative (manual checks)

The rules (hold time, unlock window, expiry, Lock, the wording of the durations) have unit tests
in MWPKit: `GrownUpGateTests`. The Family tab's hold and Lock are covered by
`SmokeTests.testGrownUpHoldUnlocksFamilyAndLockLocksAgain`. This run checks what they can't:
VoiceOver, Switch Control and Reduce Motion on a device.

The check is `GrownUpGate` (MWPKit) plus `.grownUpHold` and `GrownUpCard` in
`App/Sources/Views/GrownUpCheck.swift`. Any screen that uses it gets all of the below. Family is
the only one today. Hold time and unlock window are the gate's parameters (2 seconds and 5
minutes on Family).

## Press and hold

1. Family tab: press and hold anywhere on the page. A line fills along the bottom of the "For
   grown-ups" card. Let go early: the line disappears and nothing unlocks.
2. Hold for 2 seconds: the card reads "Changes unlocked" and the haptic taps. It locks again
   after 5 minutes or with **Lock**.
3. With **Reduce Motion** on, the line fills in steps instead of continuously, and unlocking
   and locking fade instead of springing.

## VoiceOver and Switch Control

1. VoiceOver on, Family tab: the card is one element, "For grown-ups, Press and hold here for 2
   seconds to make changes", with the action **Unlock changes** (Actions rotor; for Switch
   Control, the item's menu).
2. Choosing it asks "Unlock changes?" ("Only a grown-up should do this. It stays unlocked for 5
   minutes."). **Cancel** leaves it locked. **Unlock** unlocks.
3. Unlocked, the card's **Lock** button is reachable and the action is no longer offered.
