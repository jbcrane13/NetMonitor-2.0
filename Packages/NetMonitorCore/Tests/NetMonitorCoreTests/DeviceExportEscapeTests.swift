import NetMonitorCore
import Testing

/// A line break inside a cell must stay inside it, whichever characters make it (#948).
@Suite("Device export escaping (#948)")
struct DeviceExportEscapeTests {
    @Test(arguments: [
        ("a\r\nb", "\"a\r\nb\""),
        ("a\rb", "\"a\rb\""),
        ("\r\n=1", "\"'\r\n=1\""),
        ("\n", "\"\n\""),
        ("plain", "plain")
    ])
    func lineBreaks(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }
}
