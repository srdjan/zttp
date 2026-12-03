// Proves: any as an explicit call type argument is refused with ZTS041 at the any.
function id<T>(value: T): T { return value; }
const seed: number = 1;
const r: number = id<any>(seed);
