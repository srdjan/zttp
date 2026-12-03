// Proves: an empty type parameter list is refused with ZTS001 at the closing `>`.
function g<>(value: number): number { return value; }
