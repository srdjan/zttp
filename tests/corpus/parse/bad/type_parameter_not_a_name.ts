// Proves: a type parameter that is not a name, such as a number, is refused with ZTS001 at the parameter.
function g<1>(value: number): number { return value; }
