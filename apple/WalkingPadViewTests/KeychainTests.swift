import Testing

/// The token of an installed app is found by these two names, so they are literals here.
@Suite struct KeychainTests {
  @Test func tokenKeepsItsServiceAndAccount() {
    #expect(KeychainTokenStore.service == "com.jkrumm.walkingpad.client")
    #expect(KeychainTokenStore.account == "host-token")
  }
}
