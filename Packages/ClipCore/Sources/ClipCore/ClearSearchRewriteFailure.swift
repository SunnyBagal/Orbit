/// A quit clear committed its deletion and completed its orphan sweep, but its search-index
/// rewrite failed. Only the category is retained; no underlying error or item details.
public struct ClearSearchRewriteFailure: Error, Sendable {
  public let failure: StorageFailure
}
