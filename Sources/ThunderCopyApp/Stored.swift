import SwiftUI

/// `@State` the long way round. In this SDK `@State` is a macro whose plug-in ships
/// with Xcode but not with the Command Line Tools; the property wrapper underneath it
/// is still there, so this is what the macro expands to, written out by hand.
@propertyWrapper
struct Stored<Value>: DynamicProperty {
    private var storage: State<Value>

    init(wrappedValue value: Value) {
        storage = State(initialValue: value)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
