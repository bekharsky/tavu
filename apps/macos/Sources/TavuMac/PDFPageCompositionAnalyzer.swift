import CoreGraphics

private final class PDFCompositionScanState {
    var composition = PDFPageComposition()
    var areaScale: CGFloat = 1
    var areaStack: [CGFloat] = []
    var renderModeStack: [CGPDFInteger] = []
    let pageArea: CGFloat
    var operatorTable: CGPDFOperatorTableRef?
    var formDepth = 0
    var resourceStack: [CGPDFDictionaryRef] = []
    var textRenderMode: CGPDFInteger = 0

    init(pageArea: CGFloat) {
        self.pageArea = max(1, pageArea)
    }
}

private func scanState(_ info: UnsafeMutableRawPointer?) -> PDFCompositionScanState? {
    guard let info else { return nil }
    return Unmanaged<PDFCompositionScanState>.fromOpaque(info).takeUnretainedValue()
}

private func pdfPushState(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info) else { return }
    state.areaStack.append(state.areaScale)
    state.renderModeStack.append(state.textRenderMode)
}

private func pdfPopState(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info), let area = state.areaStack.popLast() else { return }
    state.areaScale = area
    if let mode = state.renderModeStack.popLast() { state.textRenderMode = mode }
}

private func pdfConcatMatrix(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info) else { return }
    var a: CGPDFReal = 0, b: CGPDFReal = 0, c: CGPDFReal = 0
    var d: CGPDFReal = 0, e: CGPDFReal = 0, f: CGPDFReal = 0
    // Operands are popped in reverse order. Translation does not affect area.
    guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
          CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
          CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else { return }
    state.areaScale *= abs(a * d - b * c)
}

private func pdfPaintXObject(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info) else { return }
    var rawName: UnsafePointer<CChar>?
    guard CGPDFScannerPopName(scanner, &rawName), let rawName else { return }
    let stream = CGPDFScannerGetContentStream(scanner)
    guard let object = CGPDFContentStreamGetResource(stream, "XObject", rawName),
          CGPDFObjectGetType(object) == .stream else { return }
    var xObjectStream: CGPDFStreamRef?
    guard CGPDFObjectGetValue(object, .stream, &xObjectStream), let xObjectStream else { return }
    guard let dictionary = CGPDFStreamGetDictionary(xObjectStream) else { return }
    var subtype: UnsafePointer<CChar>?
    guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype else { return }
    switch String(cString: subtype) {
    case "Image":
        state.composition.imagePaintCount += 1
        let coverage = min(1, state.areaScale / state.pageArea)
        state.composition.largestImageCoverage = max(state.composition.largestImageCoverage, coverage)
    case "Form":
        scanForm(xObjectStream, dictionary: dictionary, parent: stream, state: state)
    default:
        break
    }
}

private func scanForm(
    _ stream: CGPDFStreamRef,
    dictionary: CGPDFDictionaryRef,
    parent: CGPDFContentStreamRef,
    state: PDFCompositionScanState
) {
    guard state.formDepth < 8, let table = state.operatorTable else { return }
    var localResources: CGPDFDictionaryRef?
    _ = CGPDFDictionaryGetDictionary(dictionary, "Resources", &localResources)
    guard let resources = localResources ?? state.resourceStack.last else { return }

    let savedArea = state.areaScale
    let savedRenderMode = state.textRenderMode
    state.areaScale *= formMatrixAreaScale(dictionary)
    state.formDepth += 1
    state.resourceStack.append(resources)
    defer {
        _ = state.resourceStack.popLast()
        state.formDepth -= 1
        state.areaScale = savedArea
        state.textRenderMode = savedRenderMode
    }

    let content = CGPDFContentStreamCreateWithStream(stream, resources, parent)
    defer { CGPDFContentStreamRelease(content) }
    let nested = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(state).toOpaque())
    defer { CGPDFScannerRelease(nested) }
    _ = CGPDFScannerScan(nested)
}

private func formMatrixAreaScale(_ dictionary: CGPDFDictionaryRef) -> CGFloat {
    var matrix: CGPDFArrayRef?
    guard CGPDFDictionaryGetArray(dictionary, "Matrix", &matrix), let matrix,
          CGPDFArrayGetCount(matrix) >= 6 else { return 1 }
    var values = [CGPDFReal](repeating: 0, count: 6)
    for index in values.indices where !CGPDFArrayGetNumber(matrix, index, &values[index]) { return 1 }
    return abs(values[0] * values[3] - values[1] * values[2])
}

private func pdfShowText(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info) else { return }
    state.composition.textOperatorCount += 1
    if state.textRenderMode == 3 { state.composition.invisibleTextOperatorCount += 1 }
}

private func pdfSetTextRenderMode(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = scanState(info) else { return }
    var mode: CGPDFInteger = 0
    if CGPDFScannerPopInteger(scanner, &mode) { state.textRenderMode = mode }
}

private func pdfPaintVector(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    scanState(info)?.composition.vectorPaintCount += 1
}

/// Reads page composition from the PDF content stream. In particular, a scan
/// is recognized by an image actually painted over most of the page, rather
/// than by the mere presence or pixel dimensions of an image resource.
struct PDFPageCompositionAnalyzer {
    func analyze(_ page: CGPDFPage) -> PDFPageComposition {
        let bounds = page.getBoxRect(.mediaBox)
        let state = PDFCompositionScanState(pageArea: bounds.width * bounds.height)
        if let pageDictionary = page.dictionary {
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(pageDictionary, "Resources", &resources), let resources {
                state.resourceStack.append(resources)
            }
        }
        guard let table = CGPDFOperatorTableCreate() else { return state.composition }
        defer { CGPDFOperatorTableRelease(table) }
        state.operatorTable = table

        CGPDFOperatorTableSetCallback(table, "q", pdfPushState)
        CGPDFOperatorTableSetCallback(table, "Q", pdfPopState)
        CGPDFOperatorTableSetCallback(table, "cm", pdfConcatMatrix)
        CGPDFOperatorTableSetCallback(table, "Do", pdfPaintXObject)
        CGPDFOperatorTableSetCallback(table, "Tr", pdfSetTextRenderMode)
        for name in ["Tj", "TJ", "'", "\""] {
            CGPDFOperatorTableSetCallback(table, name, pdfShowText)
        }
        for name in ["S", "s", "f", "F", "f*", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(table, name, pdfPaintVector)
        }

        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        let info = Unmanaged.passUnretained(state).toOpaque()
        let scanner = CGPDFScannerCreate(content, table, info)
        defer { CGPDFScannerRelease(scanner) }
        _ = CGPDFScannerScan(scanner)
        return state.composition
    }
}
