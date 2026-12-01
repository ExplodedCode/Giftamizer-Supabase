// Builds the ZIP part(s) for an export and uploads them to the `exports`
// bucket. Runs in the background (EdgeRuntime.waitUntil) after
// /export/request has responded.
//
// Each part is a standalone ZIP of at most PART_LIMIT bytes, so it stays under
// storage's 50 MB FILE_SIZE_LIMIT. Every entry sits under the same root folder,
// so extracting all parts into one place merges them. data.json and
// index.html go in the last part, written after the images so they know each
// image's real file name and how many parts there are.

import { Zip, ZipDeflate, ZipPassThrough } from 'https://esm.sh/fflate@0.8.2';

import { Collected, ImageRef } from './collect.ts';
import { renderViewer } from './viewer.ts';

const PART_LIMIT = 45 * 1024 * 1024;
const DOWNLOAD_CONCURRENCY = 4;

export interface ExportRow {
	id: string;
	user_id: string;
	created_at: string;
	expires_at: string;
}

export interface ExportFile {
	path: string;
	size: number;
}

const encoder = new TextEncoder();

// The upper bound a file can add to a ZIP: local header + data descriptor +
// central directory record, plus a little for deflate's worst case.
const entryCost = (name: string, size: number) => Math.ceil(size * 1.01) + 2 * encoder.encode(name).length + 256;

class PartWriter {
	private zip!: Zip;
	private chunks: Uint8Array[] = [];
	private error: Error | null = null;
	size = 0;
	entries = 0;

	constructor() {
		this.reset();
	}

	private reset() {
		this.chunks = [];
		this.size = 0;
		this.entries = 0;
		this.error = null;
		this.zip = new Zip((err, chunk) => {
			if (err) {
				this.error = err;
				return;
			}
			this.chunks.push(chunk);
			this.size += chunk.length;
		});
	}

	fits(name: string, size: number) {
		return this.entries === 0 || this.size + entryCost(name, size) <= PART_LIMIT;
	}

	add(name: string, bytes: Uint8Array, compress: boolean) {
		const entry = compress ? new ZipDeflate(name, { level: 6 }) : new ZipPassThrough(name);
		this.zip.add(entry);
		entry.push(bytes, true);
		this.entries++;
		if (this.error) throw this.error;
	}

	// Finishes the current ZIP and returns it; the writer starts a new one.
	finish(): Blob {
		this.zip.end();
		if (this.error) throw this.error;
		const blob = new Blob(this.chunks as BlobPart[], { type: 'application/zip' });
		this.reset();
		return blob;
	}
}

// Images are uploaded through the app's cropper as PNG but labelled
// image/jpeg, so the stored content type can't be trusted; sniff instead.
const imageExtension = (bytes: Uint8Array) => {
	if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return 'png';
	if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'jpg';
	if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46) return 'gif';
	if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 && bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) return 'webp';
	return 'bin';
};

const download = async (service: any, ref: ImageRef): Promise<Uint8Array | null> => {
	try {
		const { data, error } = await service.storage.from(ref.bucket).download(ref.storagePath);
		if (error || !data) return null;
		return new Uint8Array(await data.arrayBuffer());
	} catch {
		return null;
	}
};

const formatDate = (iso: string) => new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });

export const exportRootFolder = (createdAt: string) => `giftamizer-export-${createdAt.slice(0, 10)}`;

export const buildExport = async (service: any, row: ExportRow, collected: Collected) => {
	const files: ExportFile[] = [];
	const root = exportRootFolder(row.created_at);
	const writer = new PartWriter();

	const uploadPart = async () => {
		const blob = writer.finish();
		const path = `${row.user_id}/${row.id}/part-${files.length + 1}.zip`;
		const { error } = await service.storage.from('exports').upload(path, blob, { contentType: 'application/zip', upsert: true });
		if (error) throw error;
		files.push({ path, size: blob.size });
		// Record each part straight away, so a crash later on leaves nothing untracked.
		const { error: updateError } = await service.from('data_exports').update({ files }).eq('id', row.id);
		if (updateError) throw updateError;
	};

	try {
		// --- Images ---------------------------------------------------------
		const { images } = collected;
		for (let i = 0; i < images.length; i += DOWNLOAD_CONCURRENCY) {
			const batch = images.slice(i, i + DOWNLOAD_CONCURRENCY);
			const downloaded = await Promise.all(batch.map((ref) => download(service, ref)));
			for (let j = 0; j < batch.length; j++) {
				const bytes = downloaded[j];
				if (!bytes) continue; // stays null in data.json; the viewer shows a placeholder
				const ref = batch[j];
				ref.file = `${ref.zipBase}.${imageExtension(bytes)}`;
				const name = `${root}/${ref.file}`;
				if (!writer.fits(name, bytes.length)) await uploadPart();
				writer.add(name, bytes, false); // already compressed
			}
		}

		// --- data.json + index.html (last, so they know the final layout) ---
		const render = (parts: number) => {
			collected.data.parts = parts;
			const json = encoder.encode(JSON.stringify(collected.data, null, 2));
			const html = encoder.encode(renderViewer(collected.data, { exportedOn: formatDate(row.created_at), expiresOn: formatDate(row.expires_at) }));
			return { json, html };
		};

		let parts = files.length + 1;
		let { json, html } = render(parts);
		const jsonName = `${root}/data.json`;
		const htmlName = `${root}/index.html`;
		if (writer.entries > 0 && !writer.fits(jsonName, json.length + entryCost(htmlName, html.length))) {
			await uploadPart();
			parts = files.length + 1;
			({ json, html } = render(parts));
		}
		writer.add(htmlName, html, true);
		writer.add(jsonName, json, true);
		await uploadPart();

		const total_size = files.reduce((sum, f) => sum + f.size, 0);
		const { error } = await service
			.from('data_exports')
			.update({ status: 'ready', files, total_size, completed_at: new Date().toISOString(), error: null })
			.eq('id', row.id);
		if (error) throw error;

		await notify(service, row.user_id, 'Your data is ready', `Download it from Settings before ${formatDate(row.expires_at)}.`);
		console.log(`export ${row.id}: ready, ${files.length} part(s), ${total_size} bytes, ${images.length} image(s)`);
	} catch (error) {
		console.error(`export ${row.id}: failed`, error);
		await failExport(service, row.id, files, error instanceof Error ? error.message : String(error));
		await notify(service, row.user_id, "We couldn't prepare your data", 'Please try again from Settings.');
	}
};

// Removes whatever an export uploaded and marks it failed.
export const failExport = async (service: any, id: string, files: ExportFile[], message: string) => {
	if (files.length) {
		const { error } = await service.storage.from('exports').remove(files.map((f) => f.path));
		if (error) console.error(`export ${id}: couldn't remove files`, error);
	}
	const { error } = await service
		.from('data_exports')
		.update({ status: 'failed', files: [], error: message.slice(0, 500), completed_at: new Date().toISOString() })
		.eq('id', id);
	if (error) console.error(`export ${id}: couldn't mark as failed`, error);
};

const notify = async (service: any, userId: string, title: string, body: string) => {
	const { error } = await service.from('notifications').insert([{ user_id: userId, title, body, icon: 'Download', action: 'openDataExport' }]);
	if (error) console.error('export notification error:', error);
};
