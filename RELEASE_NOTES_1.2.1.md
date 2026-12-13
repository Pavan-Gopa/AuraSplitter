# AuraSplitter 1.2.1

Fixes doubled/echoed audio playback when pressing Play in the bottom preview player.

## Fixes

- **Single active player across views & sheets**: `AudioPreviewPlayer` now enforces mutual exclusion across all preview players (bottom pane, Automation IO, and Region editor), flushing and stopping any previous player before starting playback.
- **No ghost playback when hiding or reopening the window**: Closing/hiding the main window or opening the Automation sheet stops active preview playback, and reopening the app from the Dock/tray raises the existing window instead of spawning a duplicate player window.
- **No duplicate Spacebar triggers**: Removed the redundant Spacebar handler on `AudioPreviewInteractionView` in the bottom preview pane and gated `.keyboardShortcut(.space)` while Comparison or Automation overlays are open.
- **Format-matched audio graph & clean buffer flush**: Lazily attaches `AVAudioEngine` and matches the `playerNode → gainNode → mainMixerNode` connection format to the file's sample rate and channel layout, flushing node buffers on pause/stop and handling audio hardware configuration changes.
