import Testing
@testable import ParityCore

@Test("Only fixed macOS links at the root expand for the descriptor walk")
func fixedRootLinks() {
  for name in ["var", "tmp", "etc"] {
    let physical = ["/", "private", name, "folder"]
    #expect(LogDestination.physical(["/", name, "folder"]) == physical)
    #expect(LogDestination.physical(physical) == physical)
  }
  for unchanged in [["/"], ["/", "variant"], ["/", "custom", "tmp"], ["var", "folder"], ["/", "link"]] {
    #expect(LogDestination.physical(unchanged) == unchanged)
  }
}

@Test("The store and log paths use the same root spelling for exclusion")
func protectedRootLinks() {
  let short = ["/", "var", "folders", "store"]
  let full = ["/", "private", "var", "folders", "store"]
  #expect(LogDestination.isInside(full + ["log"], store: short))
  #expect(LogDestination.isInside(short + ["log"], store: full))
  #expect(LogDestination.isInside(short, store: full))
  #expect(!LogDestination.isInside(["/", "var", "folders", "store-copy", "log"], store: full))
}
