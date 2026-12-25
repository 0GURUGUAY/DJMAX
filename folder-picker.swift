import AppKit
import Foundation

struct FolderSelection: Encodable {
    let directory: String?
    let cancelled: Bool
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let panel = NSOpenPanel()
panel.title = "Choisir le dossier des WAV"
panel.prompt = "Choisir ce dossier"
panel.canChooseDirectories = true
panel.canChooseFiles = false
panel.allowsMultipleSelection = false
panel.canCreateDirectories = false
app.activate(ignoringOtherApps: true)

let accepted = panel.runModal() == .OK
let result = FolderSelection(directory: accepted ? panel.url?.path : nil, cancelled: !accepted)
do {
    let data = try JSONEncoder().encode(result)
    FileHandle.standardOutput.write(data)
} catch {
    FileHandle.standardError.write(Data("Impossible de lire la sélection : \(error)\n".utf8))
    exit(1)
}
