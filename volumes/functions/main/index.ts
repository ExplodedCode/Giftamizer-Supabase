import { serve } from 'https://deno.land/std@0.131.0/http/server.ts';
import * as jose from 'https://deno.land/x/jose@v4.14.4/index.ts';

console.log('main function started');

const JWT_SECRET = Deno.env.get('JWT_SECRET');
const VERIFY_JWT = Deno.env.get('VERIFY_JWT') === 'true';

const DEFAULT_WORKER_LIMITS = { memoryLimitMb: 150, workerTimeoutMs: 1 * 60 * 1000 };

// `export` builds data export ZIPs in the background (EdgeRuntime.waitUntil):
// it holds one ZIP part of up to 45 MB in memory plus the copy made when
// uploading it, and may download hundreds of images.
const WORKER_LIMITS: Record<string, { memoryLimitMb: number; workerTimeoutMs: number }> = {
	export: { memoryLimitMb: 300, workerTimeoutMs: 15 * 60 * 1000 },
};

function getAuthToken(req: Request) {
	const authHeader = req.headers.get('authorization');
	if (!authHeader) {
		throw new Error('Missing authorization header');
	}
	const [bearer, token] = authHeader.split(' ');
	if (bearer !== 'Bearer') {
		throw new Error(`Auth header is not 'Bearer {token}'`);
	}
	return token;
}

async function verifyJWT(jwt: string): Promise<boolean> {
	const encoder = new TextEncoder();
	const secretKey = encoder.encode(JWT_SECRET);
	try {
		await jose.jwtVerify(jwt, secretKey);
	} catch (err) {
		console.error(err);
		return false;
	}
	return true;
}

// Functions the apps call before anyone is signed in, without a token they could send:
// app-update is the over-the-air updater plugin's check, which has no way to add headers.
const PUBLIC_FUNCTIONS = ['app-update'];

serve(async (req: Request) => {
	const isPublic = PUBLIC_FUNCTIONS.includes(new URL(req.url).pathname.split('/')[1] ?? '');
	if (req.method !== 'OPTIONS' && VERIFY_JWT && !isPublic) {
		try {
			const token = getAuthToken(req);
			const isValidJWT = await verifyJWT(token);

			if (!isValidJWT) {
				return new Response(JSON.stringify({ msg: 'Invalid JWT' }), {
					status: 401,
					headers: { 'Content-Type': 'application/json' },
				});
			}
		} catch (e) {
			console.error(e);
			return new Response(JSON.stringify({ msg: e.toString() }), {
				status: 401,
				headers: { 'Content-Type': 'application/json' },
			});
		}
	}

	const url = new URL(req.url);
	const { pathname } = url;
	const path_parts = pathname.split('/');
	const service_name = path_parts[1];

	if (!service_name || service_name === '') {
		const error = { msg: 'missing function name in request' };
		return new Response(JSON.stringify(error), {
			status: 400,
			headers: { 'Content-Type': 'application/json' },
		});
	}

	const servicePath = `/home/deno/functions/${service_name}`;
	console.error(`serving the request with ${servicePath}`);

	const { memoryLimitMb, workerTimeoutMs } = WORKER_LIMITS[service_name] ?? DEFAULT_WORKER_LIMITS;
	const noModuleCache = false;
	const importMapPath = null;
	const envVarsObj = Deno.env.toObject();
	const envVars = Object.keys(envVarsObj).map((k) => [k, envVarsObj[k]]);

	try {
		const worker = await EdgeRuntime.userWorkers.create({
			servicePath,
			memoryLimitMb,
			workerTimeoutMs,
			noModuleCache,
			importMapPath,
			envVars,
		});
		return await worker.fetch(req);
	} catch (e) {
		const error = { msg: e.toString() };
		return new Response(JSON.stringify(error), {
			status: 500,
			headers: { 'Content-Type': 'application/json' },
		});
	}
});
