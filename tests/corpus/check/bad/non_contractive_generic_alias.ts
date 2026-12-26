// Proves: a cycle through a generic alias that does not guard its argument is refused (ZTS212).
type Loop<X> = Loop<X> | X;
type Tree = Either<Tree>;
type Either<X> = X | string;

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text("ok");
}
