import SwiftUI

/// `SwiftUI.State` under another name. From the macOS 27 SDK on, `@State` is a macro whose compiler
/// plugin ships with Xcode but not with the Command Line Tools. The alias still names the property
/// wrapper, so the app builds without Xcode. Use `@ViewState` wherever you would write `@State`.
typealias ViewState = SwiftUI.State
