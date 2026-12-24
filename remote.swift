// Apps whose window is another computer: remote desktops and virtual machines. The keys pressed there belong to that
// computer, so while one of them is in front this app does nothing. The list is built in and has no
// setting: beginnings of bundle ids, in small letters, from Homebrew's casks and the apps themselves.

import Foundation

private let remoteScreens = [
    "com.apple.screensharing", "com.apple.remotedesktop", "com.carriez.rustdesk", "com.teamviewer.teamviewer", "com.philandro.anydesk",
    "com.microsoft.rdc", "com.citrix.receiver.icaviewer", "com.omnissa.horizon.client", "com.vmware.horizon", "com.amazon.workspaces",
    "com.nomachine.", "com.realvnc.", "com.tigervnc.", "com.p5sys.jump.mac.viewer", "com.edovia.screens", "com.splashtop.",
    "com.nicesoftware.dcvviewer", "com.teradici.swiftclient", "com.hoptodesk.", "com.oray.sunlogin", "com.oray.awesun", "com.oray.remote", "com.netease.uuremote", "de.jinx.jollysfastvnc", "com.virtualgl.turbovnc",
    "com.devolutions.remotedesktopmanager", "com.lemonmojo.royaltsx", "com.moonlight-stream.moonlight", "tv.parsec.",
    "com.parallels.desktop.console", "com.parallels.winapp.", "com.vmware.proxyapp", "com.2x.client.mac", "com.vmware.fusion", "com.utmapp.utm", "org.virtualbox.app.virtualbox", "codes.rambo.virtualbuddy",
]

func isRemoteScreen(_ bundleID: String?) -> Bool {
    guard let id = bundleID?.lowercased() else { return false }
    return remoteScreens.contains { id.hasPrefix($0) }
}
