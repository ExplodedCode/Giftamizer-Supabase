// Gathers everything that goes into a data export: the user's own data.
//
// `client` is a *user-scoped* client (anon key + the caller's access token),
// so every read below also goes through RLS.
//
// Other people only appear as a name, where the user's own data points at
// them: fellow group members, who a shopping-list item is for, whose item the
// user claimed, and the user's own Secret Santa match. Their emails, bios,
// photos, lists and items are never exported.

export type Bucket = 'avatars' | 'groups' | 'lists' | 'items';

// An image to copy into the ZIP. `file` is filled in by build.ts with the
// path inside the export (relative to its root folder), or null if the image
// couldn't be downloaded. Serializes to that path in data.json.
export class ImageRef {
	file: string | null = null;
	constructor(public bucket: Bucket, public storagePath: string, public zipBase: string) {}
	toJSON() {
		return this.file;
	}
}

export interface PersonRef {
	user_id: string;
	name: string;
}

export type ClaimStatus = 'planned' | 'purchased';

export interface OwnItem {
	id: string;
	name: string;
	description: string | null;
	links: string[];
	domains: string[];
	custom_fields: { name: string; value: string }[];
	favorite: boolean;
	archived: boolean;
	deleted: boolean;
	shopping_for: PersonRef | null;
	lists: string[];
	images: ImageRef[];
	sort_order: number | null;
	created_at: string;
	updated_at: string | null;
}

export interface OwnList {
	id: string;
	name: string;
	bio: string | null;
	child_list: boolean;
	pinned: boolean;
	sort_order: number | null;
	image: ImageRef | null;
	groups: string[];
	items: string[];
	created_at: string;
	updated_at: string | null;
}

export interface GroupMember {
	user_id: string;
	name: string;
	owner: boolean;
	invite: boolean;
}

export interface SecretSantaMatch {
	giver: string; // "You" or the name of one of your separate lists
	getting_gift_for: string[];
}

export interface ExportGroup {
	id: string;
	name: string;
	image: ImageRef | null;
	created_at: string | null;
	my_membership: { owner: boolean; invite: boolean; pinned: boolean; sort_order: number | null; joined_at: string };
	// Only your own match is ever exported, never the rest of the drawing.
	secret_santa: { status: string; name: string | null; date: string | null; my_matches: SecretSantaMatch[] } | null;
	members: GroupMember[];
	my_lists: string[];
}

export interface Claim {
	item_id: string;
	item_name: string | null;
	owner: PersonRef | null;
	status: ClaimStatus;
}

export interface ExportData {
	format: 'giftamizer-data-export';
	version: 1;
	exported_at: string;
	expires_at: string;
	parts: number;
	profile: Record<string, unknown> & { user_id: string; name: string; image: ImageRef | null };
	items: OwnItem[];
	lists: OwnList[];
	groups: ExportGroup[];
	claims: Claim[];
}

export interface Collected {
	data: ExportData;
	images: ImageRef[];
}

const PAGE_SIZE = 1000; // PGRST_DB_MAX_ROWS

// Pages through a query so results aren't cut off at PostgREST's row limit.
// `build` must return a fresh, deterministically ordered query each time.
const selectAll = async (build: () => any): Promise<any[]> => {
	const rows: any[] = [];
	for (let from = 0; ; from += PAGE_SIZE) {
		const { data, error } = await build().range(from, from + PAGE_SIZE - 1);
		if (error) throw error;
		rows.push(...(data ?? []));
		if (!data || data.length < PAGE_SIZE) return rows;
	}
};

const fullName = (p: { first_name?: string | null; last_name?: string | null } | null | undefined) => `${p?.first_name ?? ''} ${p?.last_name ?? ''}`.trim();

const hasImage = (token: unknown) => token !== null && token !== undefined && token !== -1 && token !== 0;

const toStatus = (code: unknown): ClaimStatus | null => (code === 'P' ? 'planned' : code === 'U' ? 'purchased' : null);

const customFields = (value: unknown) =>
	Array.isArray(value) ? value.filter((f) => f && typeof f === 'object').map((f: any) => ({ name: String(f.name ?? ''), value: String(f.value ?? '') })) : [];

const itemImages = (item: any, images: ImageRef[]) =>
	[...(item.item_images ?? [])]
		.sort((a: any, b: any) => (a.position ?? 0) - (b.position ?? 0))
		.map((img: any, index: number) => {
			const ref = new ImageRef('items', `${item.id}/${img.id}`, `images/items/${item.id}/${index + 1}`);
			images.push(ref);
			return ref;
		});

export const collectExportData = async (client: any, userId: string, exportRow: { created_at: string; expires_at: string }): Promise<Collected> => {
	const images: ImageRef[] = [];
	const names = new Map<string, string>();
	const nameOf = (id: string | null | undefined): PersonRef | null => (id ? { user_id: id, name: names.get(id) ?? 'Unknown' } : null);

	// --- Profile ------------------------------------------------------------
	const { data: profileRow, error: profileError } = await client.from('profiles').select('*').eq('user_id', userId).single();
	if (profileError) throw profileError;
	names.set(userId, fullName(profileRow));

	const profileImage = hasImage(profileRow.avatar_token) ? new ImageRef('avatars', userId, `images/profiles/${userId}`) : null;
	if (profileImage) images.push(profileImage);

	// --- Lists --------------------------------------------------------------
	const listRows = await selectAll(() => client.from('lists').select('*, lists_groups(group_id)').eq('user_id', userId).order('id'));
	const lists: OwnList[] = listRows.map((l) => {
		const image = hasImage(l.avatar_token) ? new ImageRef('lists', l.id, `images/lists/${l.id}`) : null;
		if (image) images.push(image);
		return {
			id: l.id,
			name: l.name,
			bio: l.bio ?? null,
			child_list: !!l.child_list,
			pinned: !!l.pinned,
			sort_order: l.sort_order ?? null,
			image,
			groups: (l.lists_groups ?? []).map((lg: any) => lg.group_id),
			items: [],
			created_at: l.created_at,
			updated_at: l.updated_at ?? null,
		};
	});
	const listsById = new Map(lists.map((l) => [l.id, l]));

	// --- Items (all of them, including archived, trash and shopping list) ---
	const itemRows = await selectAll(() =>
		client.from('items').select('*, item_images(id, position), items_lists(list_id)').eq('user_id', userId).order('created_at').order('id')
	);

	// --- Groups and their members (names only) ------------------------------
	const memberships = await selectAll(() =>
		client
			.from('group_members')
			.select('group_id, owner, invite, pinned, sort_order, created_at, groups(*)')
			.eq('user_id', userId)
			.order('group_id')
	);
	const acceptedGroupIds = memberships.filter((m) => !m.invite).map((m) => m.group_id as string);

	const groupMembers = acceptedGroupIds.length
		? await selectAll(() =>
				client
					.from('group_members')
					.select('group_id, user_id, owner, invite, profile:profiles(first_name, last_name)')
					.in('group_id', acceptedGroupIds)
					.order('group_id')
					.order('user_id')
		  )
		: [];
	for (const m of groupMembers) if (m.profile && !names.has(m.user_id)) names.set(m.user_id, fullName(m.profile));

	// --- Claims -------------------------------------------------------------
	const claimRows = await selectAll(() => client.from('items_status').select('item_id, status, items(id, name, user_id)').eq('user_id', userId).order('item_id'));

	// Names for anyone else your data points at (shopping list recipients,
	// owners of items you claimed) who isn't in one of your groups.
	const unknownIds = new Set<string>();
	for (const i of itemRows) if (i.shopping_item && !names.has(i.shopping_item)) unknownIds.add(i.shopping_item);
	for (const c of claimRows) if (c.items?.user_id && !names.has(c.items.user_id)) unknownIds.add(c.items.user_id);
	if (unknownIds.size) {
		const { data, error } = await client.from('profiles').select('user_id, first_name, last_name').in('user_id', [...unknownIds]);
		if (error) throw error;
		for (const p of data ?? []) names.set(p.user_id, fullName(p));
	}

	const items: OwnItem[] = itemRows.map((i) => {
		const listIds = (i.items_lists ?? []).map((il: any) => il.list_id as string);
		for (const id of listIds) listsById.get(id)?.items.push(i.id);
		return {
			id: i.id,
			name: i.name,
			description: i.description ?? null,
			links: i.links ?? [],
			domains: i.domains ?? [],
			custom_fields: customFields(i.custom_fields),
			favorite: !!i.favorite,
			archived: !!i.archived,
			deleted: !!i.deleted,
			shopping_for: nameOf(i.shopping_item),
			lists: listIds,
			images: itemImages(i, images),
			sort_order: i.sort_order ?? null,
			created_at: i.created_at,
			updated_at: i.updated_at ?? null,
		};
	});

	const claims: Claim[] = claimRows
		.filter((c) => toStatus(c.status))
		.map((c) => ({
			item_id: c.item_id,
			item_name: c.items?.name ?? null,
			owner: nameOf(c.items?.user_id),
			status: toStatus(c.status)!,
		}));

	// Secret Santa ids are a user id, or `${user_id}_${list_id}` for a separate
	// (child) list. Other people's list names aren't exported, so their
	// separate lists are described by the owner's name.
	const santaName = (uid: string) => {
		const split = uid.indexOf('_');
		const owner = split < 0 ? uid : uid.slice(0, split);
		const listId = split < 0 ? '' : uid.slice(split + 1);
		if (owner === userId) return listId ? listsById.get(listId)?.name ?? 'Your separate list' : 'You';
		const ownerName = names.get(owner) ?? 'Unknown';
		return listId ? `${ownerName}'s separate list` : ownerName;
	};

	const groups: ExportGroup[] = memberships.map((m) => {
		const g = m.groups ?? {};
		const image = !m.invite && hasImage(g.image_token) ? new ImageRef('groups', m.group_id, `images/groups/${m.group_id}`) : null;
		if (image) images.push(image);

		let secret_santa: ExportGroup['secret_santa'] = null;
		if (g.secret_santa && typeof g.secret_santa === 'object') {
			const drawing = g.secret_santa.status === 'on' && g.secret_santa.drawing && typeof g.secret_santa.drawing === 'object' ? g.secret_santa.drawing : {};
			const my_matches: SecretSantaMatch[] = [];
			for (const giver of Object.keys(drawing)) {
				if (giver !== userId && !giver.startsWith(`${userId}_`)) continue;
				const receivers: unknown[] = Array.isArray(drawing[giver]) ? drawing[giver] : [drawing[giver]];
				my_matches.push({ giver: santaName(giver), getting_gift_for: receivers.filter((r): r is string => typeof r === 'string').map(santaName) });
			}
			secret_santa = { status: String(g.secret_santa.status ?? 'off'), name: g.secret_santa.name ?? null, date: g.secret_santa.date ?? null, my_matches };
		}

		return {
			id: m.group_id,
			name: g.name ?? 'Group invite',
			image,
			created_at: g.created_at ?? null,
			my_membership: { owner: !!m.owner, invite: !!m.invite, pinned: !!m.pinned, sort_order: m.sort_order ?? null, joined_at: m.created_at },
			secret_santa,
			members: m.invite
				? []
				: groupMembers
						.filter((gm) => gm.group_id === m.group_id && gm.profile)
						.map((gm) => ({ user_id: gm.user_id, name: gm.user_id === userId ? 'You' : fullName(gm.profile), owner: !!gm.owner, invite: !!gm.invite })),
			my_lists: lists.filter((l) => l.groups.includes(m.group_id)).map((l) => l.id),
		};
	});

	const { avatar_token: _avatarToken, ...profileData } = profileRow;

	return {
		data: {
			format: 'giftamizer-data-export',
			version: 1,
			exported_at: exportRow.created_at,
			expires_at: exportRow.expires_at,
			parts: 1,
			profile: { ...profileData, user_id: userId, name: fullName(profileRow), image: profileImage },
			items,
			lists,
			groups,
			claims,
		},
		images,
	};
};
