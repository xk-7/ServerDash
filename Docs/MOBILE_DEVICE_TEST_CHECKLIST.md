# ServerDashMobile physical-device acceptance checklist

- Target: `ServerDashMobile`
- Minimum OS: iOS/iPadOS 18
- Current status: **not executed on a physical device**
- Original mobile baseline: iPhone 16e and iPad Air 11-inch (M3), 14/14 tests passed.
- UI/performance suite: 23 tests, including bounded monitoring, retry backoff,
  deletion/background races, trust cancellation, fleet classification, and search.
- 2026-09-05 final simulator run: iPhone 17 Pro and iPad Air 11-inch (M3),
  23/23 passed on each, using iOS 26.3 simulator runtime.
- Card-rendering fixtures cover 343-point phone width, 420-point tablet cards,
  light/dark appearance, and accessibility Dynamic Type. These do not replace
  device-level interaction, VoiceOver, rotation, or Split View checks below.
- Local SSH integration: in-process Citadel test host validates password,
  imported Ed25519 key, host-key callback, stdout/stderr plus exit status, PTY
  Unicode input, and PTY resize on both simulator form factors.

## Connection and security

- [ ] In the 1.0.10 candidate, check an unknown or changed key on automatic
  refresh, pull-to-refresh, Refresh All and a one-host Retry Failed batch.
  None may prompt, store trust or send a collection command.
- [ ] Open that host's details without making a connection. Refresh the
  individual host to reject, allow once, save or explicitly replace the key.
  Allowing once leaves the previous trust record intact.
- [ ] Check that a rejected credential or locked Keychain pauses automatic and
  bulk attempts across foreground transitions. An intervening timeout on a
  single-host retry must keep the hold until a valid sample arrives.
- [ ] Change an address, shared identity or password while queued and during
  collection. Old requests and old trust responses must not change the
  replacement target. Check that unrelated hosts can still refresh.
- [ ] Password authentication to a test SSH host.
- [ ] Imported unencrypted Ed25519 private key.
- [ ] Imported encrypted RSA private key and passphrase.
- [ ] Unknown host key pauses before authentication; reject closes the socket.
- [ ] Changed host key displays old and new fingerprints; reject preserves the
  stored key and approval replaces it only after confirmation.
- [ ] Command timeout and output-limit failures remain distinct.
- [ ] Device logs and exported diagnostics contain no password, passphrase,
  private-key body, command payload, or terminal session output.

## Terminal

- [ ] iPhone full-screen terminal with software-keyboard accessory actions.
- [ ] iPad terminal plus inspector in both supported landscape directions.
- [ ] Hardware keyboard input, Command-key navigation, and pointer interaction.
- [ ] Chinese IME composition and wide-character rendering.
- [ ] Rotation and Split View resize update the remote PTY dimensions.
- [ ] Background entry closes the shell; foreground requires explicit reconnect
  and does not claim that the remote process survived.

## SFTP

- [ ] Browse, create, rename, move, and recursive delete.
- [ ] Upload and download through the Files picker/exporter.
- [ ] Overwrite, skip, and automatic-rename conflict choices.
- [ ] Cancel upload/download and retry from the beginning.
- [ ] Chinese, spaces, and special characters in names.
- [ ] Background entry closes transfer state without claiming success.

## Adaptive UI and accessibility

- [ ] On the dashboard card and detail screen, confirm VoiceOver reads the
  reason, last successful check and recovery action. Check the action with
  accessibility text sizes and in each supported orientation.
- [ ] Check 5/15/30/60-second automatic refresh settings. A previous sample
  becomes overdue at 60/60/90/180 seconds, including equality. Returning to
  the foreground gives the same grace period. Failures appear immediately.
  Manual mode never flags age alone. A paused monitor stays paused after a
  successful one-off refresh.
- [ ] Verify dashboard and machine search, group/tag/monitoring filters, sorting,
  and clear-filter actions, including an empty result.
- [ ] Switch tabs during foreground monitoring; collection continues and does
  not exceed three concurrent hosts. Manual refresh bypasses retry backoff.
- [ ] Pull-to-refresh stays active until the requested batch completes.
- [ ] Delete a queued/running host and background/foreground during collection;
  stale results never restore deleted state or replace a new request.
- [ ] iPhone portrait and landscape, including the smallest supported compact
  width used by the test fleet.
- [ ] iPad landscape left/right, one-third and half Split View, and Stage Manager.
- [ ] Light and dark appearance plus Increase Contrast and Reduce Motion.
- [ ] Largest accessibility Dynamic Type sizes without clipped primary actions.
- [ ] VoiceOver can complete machine selection, trust confirmation, terminal
  reconnect, and SFTP download.
- [ ] All primary touch targets are at least 44 by 44 points.

Record device models, OS versions, SSH server versions, key algorithms, and any
failed rows before a physical-device build is considered release-ready.

## Reproducing the 1.0.10 candidate layout checks

Run `ServerDashMobileTests/MobileMonitoringLayoutTests` on the iPhone and
iPad Simulator destinations. `testNarrowPhoneMonitoringLayout` constrains the
production views to 320 × 568 points. `testSplitWidthPadMonitoringLayout`
uses 507 × 768 points. Each checks the card and detail view at the default
and Accessibility 3 text sizes. An in-memory store, temporary trust file and
scripted connection yield one valid sample followed by an authentication
failure. The two presentations must not start further attempts.

Review the `SD110_MOBILE_LAYOUT` measurements and the test attachments for
text height, ordering, overlap and scrolling to the recovery control.
Constrained containers do not exercise real iPad Split View, rotation,
physical touch or VoiceOver. Those items remain on the manual checklist.
