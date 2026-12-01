import PhotoDomain

/// The ``PhotoError`` thrown by `body`, or nil when it succeeds or throws something else.
func caughtPhotoError(_ body: () throws -> Void) -> PhotoError? {
    do {
        try body()
        return nil
    } catch let error as PhotoError {
        return error
    } catch {
        return nil
    }
}
