> **Requires:** iOS 15.0 or later (Shortcuts actions: iOS 16). iOS 26 and iOS 27 up to 27.3 beta 1 use worse_query when the signature has an App Group, and hotd0g otherwise; iOS 15 to 18 and iOS 27.3 beta 2+ use hotd0g.
> **hotd0g needs:** no special entitlement, but the signature must have an application-identifier (needed at least on iOS 16 and 17): with TrollStore or TrollStore Lite, install **WQFiles-trollstore.tipa**, not WQFiles.ipa. On iOS 18 and iOS 27 it needs a FileProvider carrier. See [Signing: hotd0g](https://github.com/kolbicz/WQFiles#signing-hotd0g-ios-161718).


# Worse Query Files 0.9.92

Pictures and videos open in full screen, and you can zoom into pictures. Files and whole folders can go to the Files app without a ZIP. When you move a file with a very long name, Cancel stays within reach. The Apps list no longer flickers during a scan.

## New

- **Zoom for pictures (#140):** pinch or double-tap to zoom in, and drag to move around.
- **Save to Files… (#143):** hands files and folders to the Files app as they are, without a ZIP. Choose a folder on the device, in iCloud Drive or on a connected drive.
  - It's in the touch and hold menu, also in search results. To save several items at once, tap **Select** and then the Share button.
  - The originals stay where they are, and files keep their date.
  - Items that can't be read and links are left out. WQ Files tells you how many before you choose the folder.
  - The items are copied into WQ Files first, so a large folder needs that much free space for a while.

## Improved

- **Pictures in full screen (#140):** pictures open without bars. Tap once to show the filename, Share and Open As, and tap again to hide them. Close with ✕, by pulling the picture down or by swiping from the left edge.
- **Videos in full screen (#140):** videos open directly in full screen, and ✕ or a swipe down leads straight back to the folder. Pinching switches between fitting and filling the screen; the iOS video player can't zoom further. Audio files open as before.
- **WQ Files in the Files app (#143):** it always appears there under On My iPhone. Before, it was missing until the first backup, because the Files app hides apps with an empty folder.
- **Share Names and Share Paths** in a selection are now in the menu of the Share button, next to Save to Files….

## Fixed

- **Flickering Apps list:** the rows stay still while a scan runs, and only the progress line changes. Before, the text could get lighter and darker each time new icons arrived, mostly with **App Store Icons** on. Icons in the Cache Cleaner and in folders now appear without the flicker too.
- **Cancel when moving (#141):** a very long filename no longer pushes Cancel and Move Here off the screen.
- **Missing bottom bar (#128):** if the bar disappears on a start screen, it should come back after about a second. The cause isn't known yet. If you see it happen, please send the Log; the line starts with `bottom bar:`.

## Translations

- Everything new is translated in every language.

## Credit

Bionicblood asked for picture zoom and full screen ([#140](https://github.com/kolbicz/WQFiles/issues/140)), and reported the covered Cancel button ([#141](https://github.com/kolbicz/WQFiles/issues/141)) and the missing bottom bar ([#128](https://github.com/kolbicz/WQFiles/issues/128)). i0ntempest asked for better integration with the Files app ([#143](https://github.com/kolbicz/WQFiles/issues/143)).

Sandbox escapes: worse_query by forcequit ([@forcequitOS](https://x.com/forcequitOS)) and hotd0g by lost ([@lost_fnm](https://x.com/lost_fnm)), both GPL-3.0-or-later.
