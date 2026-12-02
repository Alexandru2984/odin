# WebOS product roadmap

## 1. Reliable state and recovery — current delivery

A coherent checkpoint, strict import, honest failure/retry behavior, bounded
archive verification, semantic restore rehearsal, compatible rollback and
verified encrypted Drive copies. Keep the existing games checkout intact until
it can be integrated deliberately. Deployment evidence is in `RELEASE_2_1.md`.

## 2. Protocol and account hardening

Absolute HTTP deadlines, strict header/upgrade/key validation, account-capacity
and password-change concurrency checks, session revocation, focused regression
cases and production probes. Add useful backup/failure monitoring without
exposing users, commands or private paths through public metrics.

## 3. A coherent desktop on phones and larger screens

Improve the existing window manager with accessible focus handling, keyboard
navigation, saved layout/preferences, snapping, touch-friendly launch/switch
controls, safe-area/virtual-keyboard handling, readable contrast and reduced
motion. Test portrait/landscape, small screens and interrupted connections.
Build a welcome flow that lets someone try the system without knowing shell
commands, while preserving the existing terminal experience.

## 4. Useful applications and discoverable interaction

Add a VFS file explorer with preview/search/sort, an editor launcher and recent
files, command discovery/examples, a guided shell learning path and reusable
script/file templates. Clarify shared/public/private ownership in the interface;
verify authorization on the server for every application action.

Integrate the existing Minesweeper, Snake, typing game, scores and achievements
work after checking its incomplete command/browser paths. Add touch controls,
pause/resume, difficulty, daily seeds/challenges and personal bests; handle quota
and save failures visibly before granting persistent rewards. No fabricated
online users or rankings.

## 5. Social and collaborative product features

Explore opt-in rooms, presence, invitations, scoped sharing, activity updates,
cooperative challenges and controlled file collaboration. Define conflict
handling, permissions, mute/block/report controls, spam budgets and retention
before exposing new shared writes. Build one complete user journey at a time.

## 6. Release quality, CI and SEO

Make native, protocol, recovery and browser/mobile checks meaningful CI gates;
pin toolchains and vendor assets; rehearse compatible rollback and restore.
Then add metadata, canonical/social previews, sitemap/robots rules and useful
public documentation. Never index private VFS/account data. Measure actual
performance and accessibility without putting third-party code on password
entry or terminal pages.
