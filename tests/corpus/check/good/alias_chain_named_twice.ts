// Proves: the check of an alias chain in which each alias names the next one twice ends.
type A0 = A1 | (A1 & { x: number });
type A1 = A2 | (A2 & { x: number });
type A2 = A3 | (A3 & { x: number });
type A3 = A4 | (A4 & { x: number });
type A4 = A5 | (A5 & { x: number });
type A5 = A6 | (A6 & { x: number });
type A6 = A7 | (A7 & { x: number });
type A7 = A8 | (A8 & { x: number });
type A8 = A9 | (A9 & { x: number });
type A9 = A10 | (A10 & { x: number });
type A10 = A11 | (A11 & { x: number });
type A11 = A12 | (A12 & { x: number });
type A12 = A13 | (A13 & { x: number });
type A13 = A14 | (A14 & { x: number });
type A14 = A15 | (A15 & { x: number });
type A15 = A16 | (A16 & { x: number });
type A16 = A17 | (A17 & { x: number });
type A17 = A18 | (A18 & { x: number });
type A18 = A19 | (A19 & { x: number });
type A19 = A20 | (A20 & { x: number });
type A20 = A21 | (A21 & { x: number });
type A21 = A22 | (A22 & { x: number });
type A22 = A23 | (A23 & { x: number });
type A23 = A24 | (A24 & { x: number });
type A24 = A25 | (A25 & { x: number });
type A25 = A26 | (A26 & { x: number });
type A26 = A27 | (A27 & { x: number });
type A27 = A28 | (A28 & { x: number });
type A28 = A29 | (A29 & { x: number });
type A29 = A30 | (A30 & { x: number });
type A30 = A31 | (A31 & { x: number });
type A31 = A32 | (A32 & { x: number });
type A32 = A33 | (A33 & { x: number });
type A33 = A34 | (A34 & { x: number });
type A34 = A35 | (A35 & { x: number });
type A35 = A36 | (A36 & { x: number });
type A36 = A37 | (A37 & { x: number });
type A37 = A38 | (A38 & { x: number });
type A38 = A39 | (A39 & { x: number });
type A39 = A40 | (A40 & { x: number });
type A40 = { y: number };

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text("ok");
}
