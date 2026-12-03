// Proves: a combined << opener in an explicit call is the bitwise operator, refused with ZTS001 at the <<.
function id<T>(value: T): T { return value; }
const r = id<<string>>("a");
