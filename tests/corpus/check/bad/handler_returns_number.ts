// Proves: a handler whose return type is not Response is refused (ZTS204).
function handler(req: Request): number {
    return 42;
}
