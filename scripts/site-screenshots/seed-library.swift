import Foundation

// seed-library <playlists.json> <playlist name> <file>...
// Writes a VJDeck playlist library with the History group and one playlist holding the files.
// Mirrors PlaylistLibrary's Codable layout: UUID-keyed dictionaries encode as [key, value, ...].

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: seed-library <out.json> <name> <file>..."); exit(2) }
let out = URL(fileURLWithPath: args[1])
let historyID = "48535452-592D-464F-4C44-45522D56314A"
let playlistID = UUID().uuidString

var items: [[String: Any]] = []
for path in args.dropFirst(3) {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    items.append([
        "id": UUID().uuidString,
        "bookmark": bookmark.base64EncodedString(),
        "fileName": url.deletingPathExtension().lastPathComponent,
        "fileExtension": url.pathExtension,
        "sourceFilePath": url.path,
        "isMissing": false,
    ])
}
let library: [String: Any] = [
    "groups": [historyID, ["id": historyID, "name": "History", "playlistIDs": [], "isExpanded": true]],
    "playlists": [playlistID, ["id": playlistID, "name": args[2], "items": items]],
    "sidebarItems": [["group": ["_0": historyID]], ["playlist": ["_0": playlistID]]],
]
try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
try JSONSerialization.data(withJSONObject: library, options: [.prettyPrinted]).write(to: out)
print(playlistID)
