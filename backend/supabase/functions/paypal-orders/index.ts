import { handleOrder } from './handler.mjs';
Deno.serve((request: Request) => handleOrder(request, Deno.env.toObject()));
