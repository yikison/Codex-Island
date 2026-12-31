import Foundation
import CryptoKit

// swift Appcast.swift KEY DMG ReleaseNotes.json Info.plist
let args=CommandLine.arguments
guard args.count==5 else {exit(64)}
func data(_ index:Int)throws->Data {try Data(contentsOf:URL(fileURLWithPath:args[index]))}
let key=try Curve25519.Signing.PrivateKey(rawRepresentation:data(1))
let bytes=try data(2)
let plist=try PropertyListSerialization.propertyList(from:data(4),format:nil) as! [String:Any]
let build=plist["CFBundleVersion"] as! String
let version=plist["CFBundleShortVersionString"] as! String
let filename="Codex-Island-"+version+"-arm64.dmg"
let notes=(try JSONSerialization.jsonObject(with:data(3)) as! [[String:Any]])[0]
guard URL(fileURLWithPath:args[2]).lastPathComponent==filename,notes["version"] as? String==version,
      plist["SUPublicEDKey"] as? String==key.publicKey.rawRepresentation.base64EncodedString(),
      Int(build) != nil,version.range(of:#"^[0-9]+\.[0-9]+\.[0-9]+$"#,options:.regularExpression) != nil else {exit(65)}
let signature=try key.signature(for:bytes)
guard key.publicKey.isValidSignature(signature,for:bytes) else {exit(66)}
let description=(notes["changes"] as! [String]).joined(separator:"\n").replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
print("""
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Codex Island</title><item>
<title>Codex Island \(version)</title>
<sparkle:version>\(build)</sparkle:version>
<sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">\(description)</description>
<enclosure url="https://github.com/yikison/Codex-Island/releases/download/v\(version)/\(filename)" length="\(bytes.count)" type="application/octet-stream" sparkle:edSignature="\(signature.base64EncodedString())"/>
</item></channel></rss>
""")
