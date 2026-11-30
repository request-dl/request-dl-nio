//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL

struct UnsupportedProxySchemeErrorTests {

    @Test
    func theWrapper_holdsTheVariableAndTheScheme() {
        let error = UnsupportedProxySchemeError(
            Internals.UnsupportedProxySchemeError(variable: "https_proxy", scheme: "https")
        )

        #expect(error.variable == "https_proxy")
        #expect(error.scheme == "https")
    }

    /// The remedy is a proxy that speaks plain HTTP: a declared `Proxy` has no TLS mode either.
    @Test
    func theDescription_namesTheRemedy_andNotAProxyDeclaration() {
        let error = UnsupportedProxySchemeError(
            Internals.UnsupportedProxySchemeError(variable: "https_proxy", scheme: "https")
        )

        #expect(error.description.contains("https_proxy=http://host:port"))
        #expect(error.description.contains("Declaring a Proxy does not get around this"))
        #expect(!error.description.contains("or declare"))
        let internalError = Internals.UnsupportedProxySchemeError(variable: "https_proxy", scheme: "https")

        #expect(error.description == internalError.description)
    }
}
