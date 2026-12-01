import AppKit

// Finder file icons live in the resource fork; a mounted volume uses an embedded .VolumeIcon.icns instead.
guard CommandLine.arguments.count == 3,
      let icon = NSImage(contentsOfFile: CommandLine.arguments[1]),
      NSWorkspace.shared.setIcon(icon, forFile: CommandLine.arguments[2], options: []) else {
    fatalError("Could not set Finder icon. Usage: set-file-icon.swift ICON.icns FILE")
}
