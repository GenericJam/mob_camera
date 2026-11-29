// MobCameraPreviewNativeView — the SwiftUI wrapper the ui_components
// registration instantiates (registry key "MobCamera_PreviewView", the
// Mob.Component module-name encoding of MobCamera.PreviewView). Not named
// MobCameraPreviewView: core's MobRootView.swift has a private struct of that
// name (Mob.UI.camera_preview), and the two compile into one module.
//
// The UIView behind it (MobCameraPreviewLayerView, ObjC, in mob_camera_nif.m)
// hosts an AVCaptureVideoPreviewLayer on the plugin's shared capture session
// and follows it (session, facing, mirroring) by itself. The host's bridging
// header doesn't import plugin headers, so this file reaches the class through
// the ObjC runtime: +previewView by selector.
import SwiftUI

private func makeMobCameraPreviewLayerView() -> UIView {
    // The class is in the NIF's own object file, so a miss means the app was
    // linked without mob_camera's NIF.
    guard let cls = NSClassFromString("MobCameraPreviewLayerView") else {
        preconditionFailure("mob_camera: MobCameraPreviewLayerView is not linked into this app")
    }
    let factory: AnyObject = cls
    guard
        let view = factory.perform(NSSelectorFromString("previewView"))?
            .takeUnretainedValue() as? UIView
    else {
        preconditionFailure("mob_camera: +[MobCameraPreviewLayerView previewView] returned no view")
    }
    return view
}

private struct MobCameraPreviewLayerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        makeMobCameraPreviewLayerView()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

public struct MobCameraPreviewNativeView: View {
    let props: [String: Any]

    public init(props: [String: Any]) {
        self.props = props
    }

    public var body: some View {
        let width = (props["width"] as? NSNumber)?.doubleValue ?? 120
        let height = (props["height"] as? NSNumber)?.doubleValue ?? 160
        MobCameraPreviewLayerRepresentable()
            .frame(width: width, height: height)
            .clipped()
    }
}
