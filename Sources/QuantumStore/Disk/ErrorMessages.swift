import Foundation

// User-facing texts of the store errors (K-I8): the cause, then the next action, in plain English. No Swift type names,
// no errno numbers, no paths, no hashes: those stay in the typed value for logs and tests.

extension StoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .integrity:
            return "A downloaded file did not match its checksum. Press Get to download it again."
        case .io:
            return "The model store could not be read or written. Check that its disk is connected and unlocked, then try again."
        case .corrupt:
            return "A file of the model store is damaged. Remove the model and press Get to download it again."
        case .invalidDigest:
            return "A model file has an invalid name. Remove the model and press Get to download it again."
        case .notInstallable:
            return "This model is made on this Mac, so it is not downloaded. Use its Convert button instead."
        case .licenseDeclined:
            return "The licence was not accepted, so nothing was downloaded."
        case .http(let code):
            return Self.httpText(code)
        case .noManifest:
            return "This model has no download for the chosen version. Pick another version."
        case .manifestMismatch:
            return "The model's description does not match the catalogue. Refresh the catalogue and try again."
        case .notCanonical:
            return "A downloaded description could not be verified. Try again later."
        case .releaseConflict:
            return "This release of the model changed after it was installed. Remove the model and press Get to download it again."
        case .notRequired:
            return "This app has not asked for this model. Open the Models list and press Get."
        case .notInstalled:
            return "This model is not installed. Open the Models list and press Get."
        case .unknownPath:
            return "A file of this model is missing from its description. Remove the model and press Get to download it again."
        case .missingDependency:
            return "A model this one is built from is not installed. Get that model first."
        case .unreadableLease:
            return "Another Quantum app uses a newer version of the model store. Update your Quantum apps, then try again."
        case .storeOffline(let volume):
            let name = volume == "unknown" || volume.isEmpty ? "The disk that holds the models" : "The disk \"\(volume)\""
            return "\(name) is not connected. Connect it, then try again."
        case .busy:
            return "Another Quantum app is using the models. Wait until its job ends or quit it, then try again."
        case .catalogueRollback:
            return "The model catalogue is older than the one already accepted, so it was ignored. Try again later."
        case .catalogueConflict:
            return "The model catalogue could not be verified. Try again later."
        case .noAppGroup:
            return "The shared model store is not available to this app. Reinstall the app."
        case .downloadInProgress:
            return "Another Quantum app is already downloading this model. Wait until it finishes, then press Get."
        case .updateRequired(let reason):
            switch reason {
            case .schema:
                return "This version of the app cannot read the model data any more. Update the app in Quantum Portal, then try again."
            case .storeClient:
                return "This model needs a newer version of the app. Update the app in Quantum Portal, then try again."
            case .minClient:
                return "The model store needs a newer version of this app. Update the app in Quantum Portal, then try again."
            }
        case .notEnoughSpace(let needed, let free, let volume):
            let disk = volume.map { "\"\($0)\"" } ?? "the disk"
            if let needed, let free {
                return "Not enough free space on \(disk): \(Self.size(needed)) needed, \(Self.size(free)) free. Free some space, then press Get; the part already downloaded is kept."
            }
            return "There is no free space left on \(disk). Free some space, then press Get; the part already downloaded is kept."
        }
    }

    /// `ByteCountFormatter` text of a byte count (decimal units, as Finder shows).
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// One sentence per HTTP status class a blob or manifest download can end with.
    static func httpText(_ code: Int) -> String {
        switch code {
        case 401:
            return "Hugging Face asks you to sign in. Sign in with your Hugging Face token, then press Get."
        case 403:
            return "Hugging Face refused the download. If this model needs a licence, accept it on huggingface.co and sign in, then press Get."
        case 404:
            return "This model is no longer available. Refresh the model list and try again."
        case 408, 429:
            return "Hugging Face is busy. Wait a few minutes, then press Get; it resumes where it stopped."
        case 500...599:
            return "Hugging Face has a problem on its side. Try again later; Get resumes where it stopped."
        default:
            return "The server did not send the file, answer code \(code). Try again later; Get resumes where it stopped."
        }
    }
}

extension FormatError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .malformed:
            return "A model file could not be read. Try again later. If it keeps failing, update the app."
        case .unsupportedSchema:
            return "A model file is in a format this app does not know. Update the app in Quantum Portal."
        case .invalidModelId, .duplicateModelId:
            return "The model list names a model in a way this app cannot use. Try again later. If it keeps failing, update the app."
        case .invalidVariantKey:
            return "The model list offers a version this app does not know. Update the app in Quantum Portal."
        case .invalidSequence:
            return "The model catalogue carries an invalid number, so it was ignored. Try again later."
        case .invalidRelease, .invalidPath, .duplicatePath, .invalidSHA256, .invalidBytes, .totalBytesMismatch,
             .variantQuantizationMismatch, .missingSource, .unexpectedSource, .invalidSourceRevision,
             .missingProvenanceSources, .invalidProvenanceSource, .duplicateProvenanceSource, .missingRemote,
             .unexpectedRemote, .fromNotAllowed:
            return "A model's description is invalid, so it was not used. Try again later. If it keeps failing, update the app."
        }
    }
}
