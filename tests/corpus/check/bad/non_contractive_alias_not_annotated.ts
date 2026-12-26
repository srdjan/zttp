// Proves: a recursive alias whose cycle nothing guards is refused at its declaration, also when no
// variable names it (ZTS212).
type Unused = Unused | string;
type Param = Param | number;

function size(value: Param): number {
    return 1;
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ size: size(1) });
}
