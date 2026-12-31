//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL

/// `child(_:)` is `property.member` without the key path: the same value, at the same place in
/// the graph.
struct GraphValueChildTests {

    private struct Wrapper: Property {

        let inner: Path

        var body: Path {
            inner
        }
    }

    private struct Outer: Property {

        let wrapper: Wrapper

        var body: Wrapper {
            wrapper
        }
    }

    @Test
    func child_isTheValueTheDynamicMemberGives() {
        // Given
        let root = _GraphValue<HeaderGroup<Path>>.root(HeaderGroup { Path("a") })

        // When
        let viaKeyPath = root.content
        let viaClosure = root.child { $0.content }

        // Then
        #expect(viaClosure.pathway == viaKeyPath.pathway)
        #expect(viaClosure.pathway != root.pathway)
    }

    @Test
    func child_atEachLevel_keepsTheSamePathwayAsTheDynamicMember() {
        // Given
        let root = _GraphValue<Outer>.root(Outer(wrapper: Wrapper(inner: Path("x"))))

        // When
        let viaKeyPath = root.body.inner
        let viaClosure = root.child { $0.body }.child { $0.inner }
        let viaBody = root.child { $0.body }.child { $0.body }

        // Then
        #expect(viaClosure.pathway == viaKeyPath.pathway)
        #expect(viaClosure.pathway != root.pathway)
        #expect(viaBody.pathway == root.body.body.pathway)
    }

    @Test
    func resolve_ofOptionalEitherAndPartialContent_isWhatItWasBeforeKeyPathsWereLeftOut() async throws {
        // Given
        @PropertyBuilder
        func build(_ flag: Bool) -> some Property {
            BaseURL("example.com")

            if flag {
                Path("yes")
            } else {
                Path("no")
            }

            if flag {
                Query(name: "q", value: "1")
            }

            QueryGroup {
                Query(name: "g", value: "2")
            }

            HeaderGroup {
                AcceptHeader(.json)
            }

            Wrapper(inner: Path("tail"))
        }

        // When
        let yes = try await Resolve(build(true)).build()
        let no = try await Resolve(build(false)).build()

        // Then: the same requests, written without a branch or a group.
        let flatYes = try await Resolve(
            PropertyGroup {
                BaseURL("example.com")
                Path("yes")
                Query(name: "q", value: "1")
                Query(name: "g", value: "2")
                AcceptHeader(.json)
                Path("tail")
            }
        ).build()

        let flatNo = try await Resolve(
            PropertyGroup {
                BaseURL("example.com")
                Path("no")
                Query(name: "g", value: "2")
                AcceptHeader(.json)
                Path("tail")
            }
        ).build()

        #expect(yes.requestConfiguration.url == flatYes.requestConfiguration.url)
        #expect(no.requestConfiguration.url == flatNo.requestConfiguration.url)
        #expect(yes.requestConfiguration.url != no.requestConfiguration.url)
        #expect(yes.requestConfiguration.headers["Accept"] == flatYes.requestConfiguration.headers["Accept"])
        #expect(yes.requestConfiguration.headers["Accept"] == ["application/json"])
    }
}
