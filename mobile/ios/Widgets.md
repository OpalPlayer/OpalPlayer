# iPhone shortcuts, widgets and Live Activities

The standard build from `python3 scripts/ios-device.py` includes three App
Shortcuts. Use “Open Library in Opal”, “Resume playback in Opal”, or “Pause
playback in Opal”. The Open Opal screen shortcut also accepts Home, Search,
Downloads and Player. Each shortcut opens Opal and sends the action to the
existing player or router. Pause and Resume require a loaded player.

## Home Screen launcher and Live Activities

Run the following from the repository root with a paired iPhone.

```sh
python3 scripts/ios-device.py --widgets --install --launch
```

The device script builds the **OpalWidgets** scheme from
`mobile/ios/project-widgets.yml`. It signs the embedded extension first and
then the app. The same team must be able to sign `com.debpalash.opal.ios`
and `com.debpalash.opal.ios.widgets` for this device. Neither needs an App
Group for this configuration. The small widget opens Home. The medium
widget also links to Search, Library and Downloads. The Home Screen
launcher stays static during playback. Live Activities use ActivityKit
to display playback on the Lock Screen and Dynamic Island.

For a manual Xcode build, first prepare device libraries and assets with
the device script. Run `xcodegen generate --spec mobile/ios/project-widgets.yml`
and open `mobile/ios/OpalWidgets.xcodeproj`. Select the **OpalWidgets**
scheme, set the team for both targets and match their version and build
numbers. Regenerating the project replaces local Xcode settings.

## Optional playback on the Home Screen

To display the current title and progress on the Home Screen, provision
both targets with the App Group `group.com.debpalash.opal.ios`. After
preparing device libraries and assets, generate this separate project.

```sh
xcodegen generate --spec mobile/ios/project-shared-widgets.yml
open mobile/ios/OpalSharedWidgets.xcodeproj
```

Use the same scheme and Xcode signing steps above. If using your own
identifiers, update both bundle IDs and the project-level `OPAL_APP_GROUP`
setting. The extension ID must begin with the app ID followed by a dot.
The device script's `--widgets` option always builds the launcher variant.

## Device checks

- Test Home and each link on the medium widget.
- Enable Live Activities for Opal, then start a nonprivate item in the
  foreground. Check the Lock Screen and Dynamic Island where available.
  Pause, seek and resume. Tap the activity to reopen Player, then close
  playback to clear it. Progress uses native timer views.
- With the App Group build, check that the Home Screen widget opens Player
  during playback. Private playback should leave no shared title. WidgetKit
  controls refresh timing, so a previous snapshot may persist temporarily.
- Test Siri phrases and URL routes after a cold launch. Only five exact
  navigation links are accepted. No URL command runs playback, opens
  arbitrary media or changes settings.
