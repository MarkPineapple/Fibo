import SwiftUI

@main
struct FilmCameraApp: App {
    var body: some Scene {
        WindowGroup { Text("胶片相机").foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black) }
    }
}
