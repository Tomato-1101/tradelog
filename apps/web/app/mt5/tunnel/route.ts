import { ensureTunnel } from '@/lib/mt5/tunnel';

export const dynamic = 'force-dynamic';

export async function GET() {
  return Response.json(await ensureTunnel());
}
