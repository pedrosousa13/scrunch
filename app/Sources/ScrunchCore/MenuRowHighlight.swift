/// When a menu bar menu row shows its highlight (docs/design/README.md, "Menu bar menu"; #16).
public enum MenuRowHighlight {
    /// Like a native menu item: highlighted under the pointer or keyboard focus, never at rest, and
    /// never while disabled.
    public static func isHighlighted(isEnabled: Bool, isHovered: Bool, isFocused: Bool) -> Bool {
        isEnabled && (isHovered || isFocused)
    }
}
