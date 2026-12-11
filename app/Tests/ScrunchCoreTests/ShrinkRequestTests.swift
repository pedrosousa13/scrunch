import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol
import Testing

/// The request and response of the local interface (#141): what the scrunch command sends the
/// app, and the JSON it prints.
@Suite struct ShrinkRequestTests {
    @Test func aRequestComesBackTheSameFromItsWireForm() throws {
        let request = ShrinkRequest(
            preset: .smallest, force: true,
            files: [.init(input: 0, output: 0), .init(input: 1, output: 2)]
        )

        #expect(try ShrinkRequest(wire: request.wire()) == request)
    }

    @Test func aRequestWithNoPresetKeepsNone() throws {
        let request = ShrinkRequest(preset: nil, force: false, files: [.init(input: 0, output: 0)])

        #expect(try ShrinkRequest(wire: request.wire()).preset == nil)
    }

    @Test func aResponseComesBackTheSameFromItsWireForm() throws {
        let response = ShrinkResponse(files: [
            .shrunk(inputSize: 1000, outputSize: 400),
            .skipped("already shrunk", inputSize: 900),
            .failed("could not read the file"),
        ])

        #expect(try ShrinkResponse(wire: response.wire()) == response)
    }

    @Test func theJSONNamesEachFileWithItsSizesOutputOrReason() throws {
        var shrunk = ShrinkFileResult.shrunk(inputSize: 1000, outputSize: 400)
        shrunk.input = "/tmp/a.png"
        shrunk.output = "/tmp/out/a.png"
        var skipped = ShrinkFileResult.skipped("already shrunk", inputSize: 900)
        skipped.input = "/tmp/b.png"

        let json = String(decoding: ShrinkResponse(files: [shrunk, skipped]).json(), as: UTF8.self)

        #expect(json == """
            {
              "files" : [
                {
                  "input" : "/tmp/a.png",
                  "inputSize" : 1000,
                  "output" : "/tmp/out/a.png",
                  "outputSize" : 400,
                  "status" : "shrunk"
                },
                {
                  "input" : "/tmp/b.png",
                  "inputSize" : 900,
                  "reason" : "already shrunk",
                  "status" : "skipped"
                }
              ]
            }
            """)
    }

    @Test func anErrorAloneIsTheWholeJSON() {
        let json = String(decoding: ShrinkResponse(error: "Scrunch is not running").json(), as: UTF8.self)

        #expect(json == """
            {
              "error" : "Scrunch is not running",
              "files" : [

              ]
            }
            """)
    }

    @Test func aRunFailsWhenAnyFileFailedOrThereIsAnError() {
        #expect(!ShrinkResponse(files: [.shrunk(inputSize: 2, outputSize: 1), .unchanged("already optimal", inputSize: 1)]).failed)
        #expect(!ShrinkResponse(files: [.skipped("already shrunk", inputSize: 1)]).failed)
        #expect(ShrinkResponse(files: [.shrunk(inputSize: 2, outputSize: 1), .failed("no")]).failed)
        #expect(ShrinkResponse(error: "Scrunch is not running").failed)
    }
}
