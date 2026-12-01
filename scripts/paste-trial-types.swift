func matchesPasteTrialTypes(_ types: [String], plain: Bool) -> Bool {
  let available = Set(types)
  guard available.contains("com.sunnybagal.orbit.item-id"),
        available.contains("public.utf8-plain-text") else { return false }
  if plain {
    return available.isDisjoint(with: [
      "public.rtf", "public.html", "NeXT Rich Text Format v1.0 pasteboard type"
    ])
  }
  return available.contains("public.rtf")
}
