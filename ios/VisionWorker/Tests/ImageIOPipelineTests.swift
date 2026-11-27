import XCTest
@testable import VisionWorker

@MainActor
final class ImageIOPipelineTests: XCTestCase {
    func testReadsRealPNGMetadataWithoutWasmExecution() async throws {
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX2kAAAAASUVORK5CYII="
        ))
        let result = try await ImageIOPipeline().execute(imageData: png)
        XCTAssertEqual(result.image.width, 1)
        XCTAssertEqual(result.image.height, 1)
        XCTAssertEqual(result.image.format, "public.png")
        XCTAssertGreaterThanOrEqual(result.metadataMS, 0)
        XCTAssertEqual(result.wasm.status, "not_implemented")
    }

    func testRejectsNonImageData() async {
        do {
            _ = try await ImageIOPipeline().execute(imageData: Data("not an image".utf8))
            XCTFail("Dados inválidos não devem produzir metadados")
        } catch PipelineError.invalidImage {
            // Esperado: não há resultado fictício para imagem inválida.
        } catch { XCTFail("Erro inesperado: \(error)") }
    }
}
