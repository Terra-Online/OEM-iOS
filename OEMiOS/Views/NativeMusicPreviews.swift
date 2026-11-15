import SwiftUI

#if DEBUG
#Preview("Native controller baseline") {
    NativeMusicControllerProbe()
}

#Preview("Native horizontal bar") {
    NativeMusicProbe().frame(width: 390, height: 260)
}

#Preview("Native rotated four items") {
    NativeMusicProbe(vertical: true).frame(width: 200, height: 280)
}

#Preview("Native rotated eleven items") {
    NativeMusicProbe(vertical: true, count: 11).frame(width: 200, height: 660)
}
#endif
