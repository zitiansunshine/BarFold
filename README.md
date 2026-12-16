# BarFold

This is a lightweight macOS utility for hiding the System & App Protection Override menu bar indicator in macOS 27.3 (Built using Astra 6.3).

The app does not require Full Disk Access, or the "System & App Protection Override", or the SIP to be disabled. It only requires access to `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/` to update the menu bar to remove the icon on the menubar. It also supports continuously removing the icon after awaking from sleep or reboot (requires the app to be auto-run during login).

The app does not automatically hide "Live Activities" in macOS 27.3.

<img src="assets/barfold.png" alt="BarFold control window" width="250"><br>
<em>Figure 1. BarFold is running</em>

![Before running BarFold](assets/before.png)<br>
*Figure 2. Before running BarFold*

![After running BarFold](assets/after.png)<br>
*Figure 3. After running BarFold*
