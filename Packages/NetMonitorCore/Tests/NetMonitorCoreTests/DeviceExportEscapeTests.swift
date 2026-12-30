import NetMonitorCore
import Testing

/// A line break inside a cell must stay inside it, whichever characters make it (#948).
@Suite("Device export escaping (#948)")
struct DeviceExportEscapeTests {
    @Test(arguments: [
        ("a\r\nb", "\"a\r\nb\""),
        ("a\rb", "\"a\rb\""),
        ("\r\n=1", "\"'\r\n=1\""),
        ("\n", "\"'\n\""),
        ("\n=1", "\"'\n=1\""),
        ("plain", "plain")
    ])
    func lineBreaks(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }

    /// Some spreadsheets may read a full-width sign as the plain one; only the first character counts (#977).
    @Test(arguments: [
        ("\u{FF1D}1", "'\u{FF1D}1"),
        ("\u{FF0B}1", "'\u{FF0B}1"),
        ("\u{FF0D}1", "'\u{FF0D}1"),
        ("\u{FF20}A1", "'\u{FF20}A1"),
        ("a\u{FF1D}1", "a\u{FF1D}1")
    ])
    func fullWidthSigns(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }
}
