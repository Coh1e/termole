test "isolated delayed clipboard invalidates a pending grant during rendering" {
    try @import("app").testIsolatedClipboard();
}
