-- 设置 DMG 安装窗口的图标布局与背景（在挂载的可写镜像上执行）
tell application "Finder"
	tell disk "ScreenRecorder"
		open
		delay 1
		set current view of container window to icon view
		set toolbar visible of container window to false
		set statusbar visible of container window to false
		set bounds of container window to {100, 100, 760, 500}
		set theViewOptions to the icon view options of container window
		set arrangement of theViewOptions to not arranged
		set icon size of theViewOptions to 128
		try
			set background picture of theViewOptions to file ".background:background.png"
		end try
		set position of item "ScreenRecorder.app" to {180, 190}
		set position of item "Applications" to {480, 190}
		update container window
		close
	end tell
end tell
