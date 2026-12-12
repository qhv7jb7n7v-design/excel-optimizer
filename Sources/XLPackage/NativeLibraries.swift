import CXML
import CZlib

/// The system libraries the format layer is built on. Lets tests prove that they link.
public enum NativeLibraries {
    public static var zlibVersion: String {
        guard let version = CZlib.zlibVersion() else { return "" }
        return String(cString: version)
    }

    /// Aborts inside libxml2 itself if the runtime library is incompatible with the headers.
    public static func checkLibXML2() {
        xmlCheckVersion(LIBXML_VERSION)
    }
}
