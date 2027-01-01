import NetMonitorCore
import Testing

/// A line break inside a cell must stay inside it, whichever characters make it (#948).
@Suite("Device export escaping (#948)")
struct DeviceExportEscapeTests {
    @Test(arguments: [
        ("a\r\nb", "\"a\r\nb\""),
        ("a\rb", "\"a\rb\""),
        ("\r\n=1", "\"'\r\n'=1\""),
        ("\n", "\"'\n\""),
        ("\n=1", "\"'\n'=1\""),
        ("plain", "plain")
    ])
    func lineBreaks(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }

    /// Some spreadsheets may read a full-width sign as the plain one; a sign later in the cell is left alone (#977).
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

    /// LibreOffice Calc can trim leading spaces and then run what follows, so the sign behind them counts (#977).
    @Test(arguments: [
        (" =1", "' =1"),
        ("   +1", "'   +1"),
        (" =SUM(1,1)", "\"' =SUM(1,1)\""),
        (" \u{FF1D}1", "' \u{FF1D}1"),
        (" \t=1", "' \t'=1"),
        (" plain", " plain"),
        ("a =1", "a =1"),
        ("  ", "  ")
    ])
    func leadingSpaces(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }

    /// Swift can join a comma or quote and the scalar beside it into one character; it still ends a cell (#977).
    /// The first two ran as formulas in LibreOffice Calc.
    @Test(arguments: [
        ("A\u{600},=1", "\"A\u{600},=1\""),
        ("A\u{110BD},=1", "\"A\u{110BD},=1\""),
        ("A,\u{301}=1", "\"A,\u{301}=1\""),
        ("A\"\u{301},=1", "\"A\"\"\u{301},=1\""),
        ("A\"\u{301}B", "\"A\"\"\u{301}B\""),
        ("A\u{600}\"B", "\"A\u{600}\"\"B\"")
    ])
    func joinedSeparators(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }

    /// Split on `;` or tabs, the quotes around the cell don't count, so a sign after one of these starts a cell
    /// of its own (#1117). The last four have none there.
    @Test(arguments: [
        ("TV;=1;x", "TV;'=1;x"),
        ("TV; =1;;=2", "TV; '=1;;'=2"),
        ("TV;\"=1", "\"TV;\"\"'=1\""),
        ("TV\t=1", "TV\t'=1"),
        ("TV\n=1", "\"TV\n'=1\""),
        ("TV\r=1", "\"TV\r'=1\""),
        ("TV\u{600};=1", "TV\u{600};'=1"),
        ("TV;+1;-1;@A1", "TV;'+1;'-1;'@A1"),
        ("TV;\u{FF1D}1;\u{FF0B}1;\u{FF0D}1;\u{FF20}A1", "TV;'\u{FF1D}1;'\u{FF0B}1;'\u{FF0D}1;'\u{FF20}A1"),
        ("TV; Guest", "TV; Guest"),
        ("TV;a=1", "TV;a=1"),
        ("TV, =1", "\"TV, =1\""),
        ("TV\nden", "\"TV\nden\"")
    ])
    func laterCells(value: String, cell: String) {
        #expect(DeviceExport.csvEscape(value) == cell)
    }
}
