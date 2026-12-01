// Renders index.html for a data export: one self-contained page, styled like
// the app (colors, cards and chips copied from the frontend's src/index.css
// and components), that opens straight from the extracted folder.
//
// It makes no network requests and needs no JavaScript. The only script is
// an optional inline onerror that hides a photo whose file isn't there (e.g.
// a part that wasn't extracted), revealing the placeholder behind it.
//
// Everything that came from a user goes through esc(), and links are only
// kept for http(s) URLs.

import type { ClaimStatus, ExportData, ExportGroup, ImageRef, OwnItem, OwnList } from './collect.ts';

export interface ViewerMeta {
	exportedOn: string;
	expiresOn: string;
}

const esc = (value: unknown) =>
	String(value ?? '')
		.replace(/&/g, '&amp;')
		.replace(/</g, '&lt;')
		.replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;')
		.replace(/'/g, '&#39;');

const safeUrl = (value: string) => {
	try {
		const url = new URL(value);
		return url.protocol === 'http:' || url.protocol === 'https:' ? url.href : null;
	} catch {
		return null;
	}
};

const domainOf = (link: string, fallback?: string) => {
	if (fallback) return fallback;
	try {
		return new URL(link).hostname.replace(/^www\./, '');
	} catch {
		return link;
	}
};

const formatDate = (iso: string | null | undefined) => (iso ? new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' }) : '');

const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? '' : 's'}`;

const initial = (name: string) => esc((name.trim()[0] ?? '?').toUpperCase());

// --- Icons (lucide paths; the gift is the app's own GiftIcon) ---------------
const GIFT_PATH =
	'M314.6,155.9l45.4,77.2h-1.7h-93.9c-28.8,0-52.2-23.3-52.2-52.2s23.3-52.2,52.2-52.2h2.9 C286.7,128.8,304.8,139.1,314.6,155.9z M149.6,180.9c0,18.8,4.6,36.5,12.5,52.2h-54.2c-23.1,0-41.7,18.6-41.7,41.7v83.5 c0,23.1,18.6,41.7,41.7,41.7h584.2c23.1,0,41.7-18.6,41.7-41.7v-83.5c0-23.1-18.6-41.7-41.7-41.7h-54.2c8-15.6,12.5-33.4,12.5-52.2 c0-63.4-51.4-114.7-114.7-114.7h-2.9c-41.6,0-80.2,22-101.3,57.9L400,177.7l-31.4-53.5c-21.1-36-59.7-58-101.3-58h-2.9 C201,66.2,149.6,117.6,149.6,180.9z M587.8,180.9c0,28.8-23.3,52.2-52.2,52.2h-93.9H440l45.4-77.2c9.9-16.8,27.9-27.1,47.3-27.1h2.9 C564.4,128.8,587.8,152.1,587.8,180.9z M107.9,441.7v229.5c0,34.6,28,62.6,62.6,62.6h187.8V441.7H107.9z M441.7,733.8h187.8 c34.6,0,62.6-28,62.6-62.6V441.7H441.7V733.8z';
const giftIcon = (cls = '') => `<svg class="${cls}" viewBox="0 0 800 800" fill="currentColor" aria-hidden="true"><path d="${GIFT_PATH}"/></svg>`;
const lucide = (paths: string, cls = 'icon') =>
	`<svg class="${cls}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;
const ICON = {
	heart: `<svg class="icon heart" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M19 14c1.49-1.46 3-3.21 3-5.5A5.5 5.5 0 0 0 16.5 3c-1.76 0-3 .5-4.5 2-1.5-1.5-2.74-2-4.5-2A5.5 5.5 0 0 0 2 8.5c0 2.3 1.5 4.05 3 5.5l7 7Z"/></svg>`,
	link: lucide('<path d="M15 3h6v6"/><path d="M10 14 21 3"/><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/>'),
	list: lucide('<rect width="8" height="4" x="8" y="2" rx="1" ry="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/><path d="m9 14 2 2 4-4"/>'),
	baby: lucide('<path d="M9 12h.01"/><path d="M15 12h.01"/><path d="M10 16c.5.3 1.2.5 2 .5s1.5-.2 2-.5"/><path d="M19 6.3a9 9 0 0 1 1.8 3.9 2 2 0 0 1 0 3.6 9 9 0 0 1-17.6 0 2 2 0 0 1 0-3.6A9 9 0 0 1 12 3c2 0 3.5 1.1 3.5 2.5s-.9 2.5-2 2.5c-.8 0-1.5-.4-1.5-1"/>'),
	images: lucide('<path d="M18 22H4a2 2 0 0 1-2-2V6"/><path d="m22 13-1.296-1.296a2.41 2.41 0 0 0-3.408 0L11 18"/><circle cx="12" cy="8" r="2"/><rect width="16" height="16" x="6" y="2" rx="2"/>', 'icon-xs'),
	clock: lucide('<circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/>', 'icon-xs'),
	check: lucide('<path d="M20 6 9 17l-5-5"/>', 'icon-xs'),
	info: lucide('<circle cx="12" cy="12" r="10"/><path d="M12 16v-4"/><path d="M12 8h.01"/>'),
};

// A photo layered over its placeholder; if the file is missing the photo
// removes itself and the placeholder shows.
const photo = (image: ImageRef | null, placeholder: string, cls: string) =>
	`<span class="photo ${cls}"><span class="placeholder">${placeholder}</span>${
		image?.file ? `<img src="${esc(image.file)}" alt="" loading="lazy" onerror="this.remove()">` : ''
	}</span>`;

const avatar = (image: ImageRef | null, name: string, cls = 'avatar') => photo(image, initial(name), cls);

const chip = (label: string, variant = '', icon = '') => `<span class="chip ${variant}">${icon}${esc(label)}</span>`;

const statusChip = (status: ClaimStatus | null, claimedByYou: boolean) => {
	if (status === 'planned') return chip(claimedByYou ? 'Planned by you' : 'Planned', 'planned', ICON.clock);
	if (status === 'purchased') return chip(claimedByYou ? 'Purchased by you' : 'Purchased', 'purchased', ICON.check);
	return chip('Available', 'available', giftIcon('icon-xs'));
};

const links = (item: { links: string[]; domains: string[] }) => {
	const rendered = item.links
		.map((link, i) => {
			const href = safeUrl(link);
			const label = esc(domainOf(link, item.domains[i]));
			return href ? `<a class="link-btn" href="${esc(href)}" target="_blank" rel="noopener noreferrer">${ICON.link}${label}</a>` : `<span class="link-btn">${label}</span>`;
		})
		.join('');
	return rendered ? `<div class="row wrap gap-sm">${rendered}</div>` : '';
};

const itemCard = (item: OwnItem, chips: string[], extra = '') => {
	const [first, ...rest] = item.images;
	const count = item.images.length;
	const fields = item.custom_fields
		.filter((f) => f.name || f.value)
		.map((f) => `<span>${esc(f.name)}: <b>${esc(f.value)}</b></span>`)
		.join('');
	return `<article class="card item">
		<div class="item-thumb">${photo(first ?? null, giftIcon('icon-lg'), 'thumb')}${
		count > 1 ? `<span class="count">${ICON.images}${count}</span>` : ''
	}</div>
		<div class="item-body">
			<h3 class="item-title">${esc(item.name)}${item.favorite ? ICON.heart : ''}</h3>
			${item.description ? `<p class="muted pre">${esc(item.description)}</p>` : ''}
			${fields ? `<div class="fields">${fields}</div>` : ''}
			${chips.length ? `<div class="row wrap gap-sm">${chips.join('')}</div>` : ''}
			${links(item)}
			${extra}
			${rest.length ? `<div class="row wrap gap-sm">${rest.map((img) => photo(img, giftIcon('icon-sm'), 'mini')).join('')}</div>` : ''}
		</div>
	</article>`;
};

const empty = (text: string) => `<p class="empty">${esc(text)}</p>`;

// --- Sections ----------------------------------------------------------------

const yesNo = (value: unknown) => (value ? 'On' : 'Off');

const profileSection = (data: ExportData) => {
	const p = data.profile as Record<string, any>;
	const settings: [string, string][] = [
		['Email', p.email ?? ''],
		['Member since', formatDate(p.created_at)],
		['Home page', p.home ?? '/'],
		['Lists', yesNo(p.enable_lists)],
		['Archive', yesNo(p.enable_archive)],
		['Trash', yesNo(p.enable_trash)],
		['Feed', yesNo(p.enable_feed ?? true)],
		['Snowfall', yesNo(p.enable_snowfall)],
		['Invite emails', yesNo(p.email_invites)],
		['Promotional emails', yesNo(p.email_promotional)],
	];
	return `<section id="profile">
		<h2>Profile</h2>
		<div class="card profile">
			${avatar(data.profile.image, data.profile.name, 'avatar avatar-xl')}
			<div class="stack">
				<p class="title">${esc(data.profile.name)}</p>
				${p.bio ? `<p class="muted pre">${esc(p.bio)}</p>` : ''}
				<dl class="settings">${settings.map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('')}</dl>
			</div>
		</div>
	</section>`;
};

const itemsSection = (data: ExportData) => {
	const listName = new Map(data.lists.map((l) => [l.id, l.name]));
	const items = [...data.items].sort((a, b) => Number(a.archived || a.deleted) - Number(b.archived || b.deleted) || (a.sort_order ?? 0) - (b.sort_order ?? 0));
	const cards = items.map((item) => {
		const chips = item.lists.map((id) => chip(listName.get(id) ?? id, '', ICON.list));
		if (item.shopping_for) chips.push(chip(`Shopping list · for ${item.shopping_for.name}`, 'festive'));
		if (item.archived) chips.push(chip('Archived'));
		if (item.deleted) chips.push(chip('Trash', 'destructive'));
		return itemCard(item, chips);
	});
	return `<section id="items">
		<h2>My Items <span class="count-label">${data.items.length}</span></h2>
		<div class="stack">${cards.join('') || empty("You haven't added any items.")}</div>
	</section>`;
};

const listRow = (list: OwnList, groupName: Map<string, string>) => {
	const groups = list.groups.map((id) => chip(groupName.get(id) ?? 'Group', 'primary'));
	return `<div class="card list-row">
		${photo(list.image, list.child_list ? ICON.baby : ICON.list, 'avatar list-avatar')}
		<div class="grow stack-xs">
			<p class="strong">${esc(list.name)}${list.child_list ? ` ${chip('Separate list', '', ICON.baby)}` : ''}</p>
			${list.bio ? `<p class="muted small pre">${esc(list.bio)}</p>` : ''}
			<div class="row wrap gap-sm">${groups.join('') || `<span class="warning small">Not shared with any groups</span>`}</div>
		</div>
		<span class="muted small nowrap">${plural(list.items.length, 'item')}</span>
	</div>`;
};

const listsSection = (data: ExportData, groupName: Map<string, string>) => {
	const lists = [...data.lists].sort((a, b) => (a.sort_order ?? 0) - (b.sort_order ?? 0) || a.name.localeCompare(b.name));
	return `<section id="lists">
		<h2>My Lists <span class="count-label">${data.lists.length}</span></h2>
		<div class="stack narrow">${lists.map((l) => listRow(l, groupName)).join('') || empty("You don't have any lists.")}</div>
	</section>`;
};

const groupTile = (group: ExportGroup) => `<a class="card group-tile" href="#group-${esc(group.id)}">
	${photo(group.image, `<span class="tile-initial">${initial(group.name)}</span>`, 'tile-image')}
	<span class="tile-name">${esc(group.name)}</span>
</a>`;

const groupDetail = (group: ExportGroup, data: ExportData) => {
	const m = group.my_membership;
	const role = m.invite ? chip('Invited', 'festive') : m.owner ? chip('Owner', 'primary') : chip('Member');
	const myLists = group.my_lists.map((id) => data.lists.find((l) => l.id === id)?.name ?? id);
	const santa = group.secret_santa;
	const santaBlock =
		santa && santa.my_matches.length
			? `<div class="santa">
				<p class="strong">${esc(santa.name || 'Secret Santa')}</p>
				${santa.date ? `<p class="small">${esc(santa.date)}</p>` : ''}
				${santa.my_matches
					.map((match) => `<p class="small">${match.giver === 'You' ? "You're" : `${esc(match.giver)} is`} getting a gift for: <b>${esc(match.getting_gift_for.join(', '))}</b></p>`)
					.join('')}
			</div>`
			: '';
	const members = group.members
		.map((member) => {
			// Only your own photo is in the export; everyone else shows their initial.
			const isYou = member.user_id === data.profile.user_id;
			const label = isYou ? 'You' : member.name;
			return `<span class="member">${avatar(isYou ? data.profile.image : null, label, 'avatar avatar-sm')}<span>${esc(label)}</span>${
				member.owner ? chip('Owner', 'primary') : ''
			}${member.invite ? chip('Invited', 'festive') : ''}</span>`;
		})
		.join('');
	return `<div class="card group-detail" id="group-${esc(group.id)}">
		<div class="row gap">
			${photo(group.image, initial(group.name), 'avatar avatar-lg square')}
			<div class="grow stack-xs">
				<p class="title">${esc(group.name)} ${role}</p>
				<p class="muted small">${m.invite ? 'You were invited to this group' : `Joined ${esc(formatDate(m.joined_at))}`}${m.pinned ? ' · Pinned' : ''}</p>
			</div>
		</div>
		${santaBlock}
		${members ? `<div><p class="label">Members</p><div class="row wrap gap-sm">${members}</div></div>` : ''}
		${myLists.length ? `<div><p class="label">Your lists shared here</p><div class="row wrap gap-sm">${myLists.map((n) => chip(n, '', ICON.list)).join('')}</div></div>` : ''}
	</div>`;
};

const groupsSection = (data: ExportData) => {
	const groups = [...data.groups].sort((a, b) => Number(a.my_membership.invite) - Number(b.my_membership.invite) || (a.my_membership.sort_order ?? 0) - (b.my_membership.sort_order ?? 0) || a.name.localeCompare(b.name));
	return `<section id="groups">
		<h2>Groups <span class="count-label">${groups.length}</span></h2>
		${groups.length ? `<div class="tiles">${groups.map(groupTile).join('')}</div><div class="stack">${groups.map((g) => groupDetail(g, data)).join('')}</div>` : empty("You aren't in any groups.")}
	</section>`;
};

const claimsSection = (data: ExportData) => `<section id="claims">
	<h2>Claims <span class="count-label">${data.claims.length}</span></h2>
	<p class="muted small">Items you've marked as planned or purchased.</p>
	<div class="stack narrow">${
		data.claims
			.map(
				(c) => `<div class="card list-row">
		<span class="avatar list-avatar"><span class="placeholder">${giftIcon('icon-sm')}</span></span>
		<div class="grow stack-xs"><p class="strong">${esc(c.item_name ?? 'An item you can no longer see')}</p>${c.owner ? `<p class="muted small">For ${esc(c.owner.name)}</p>` : ''}</div>
		${statusChip(c.status, true)}
	</div>`
			)
			.join('') || empty("You haven't claimed anything.")
	}</div>
</section>`;

// --- Styles (tokens from the frontend's src/index.css) -----------------------
const STYLES = `
:root{color-scheme:light;--radius:.75rem;--background:#fafafa;--foreground:#09090b;--card:#fff;--primary:#059669;--primary-hover:#047857;--primary-foreground:#fff;--secondary:#f4f4f5;--muted:#f4f4f5;--muted-foreground:#71717a;--accent:#f4f4f5;--festive:#f59e0b;--destructive:#dc2626;--border:#e4e4e7;--status-available:#059669;--status-planned:#d97706;--status-purchased:#dc2626;--sidebar:#fff}
@media (prefers-color-scheme:dark){:root{color-scheme:dark;--background:#09090b;--foreground:#fafafa;--card:#18181b;--primary:#10b981;--primary-hover:#34d399;--primary-foreground:#022c22;--secondary:#27272a;--muted:#27272a;--muted-foreground:#a1a1aa;--accent:#27272a;--festive:#fbbf24;--destructive:#ef4444;--border:rgba(255,255,255,.1);--status-available:#34d399;--status-planned:#fbbf24;--status-purchased:#f87171;--sidebar:#18181b}}
*{box-sizing:border-box}
html{scroll-behavior:smooth;scroll-padding-top:7rem}
body{margin:0;background:var(--background);color:var(--foreground);font-family:'Inter Variable',Inter,ui-sans-serif,system-ui,-apple-system,'Segoe UI',sans-serif;font-size:14px;line-height:1.43;-webkit-font-smoothing:antialiased}
a{color:inherit}
p{margin:0}
h2{font-size:18px;line-height:28px;font-weight:600;margin:0 0 12px;display:flex;align-items:center;gap:8px}
h3{margin:0}
header{position:sticky;top:0;z-index:10;display:flex;align-items:center;gap:8px;height:56px;padding:0 16px;background:var(--sidebar);border-bottom:1px solid var(--border)}
header .brand{font-size:18px;font-weight:600;letter-spacing:-.025em}
header .meta{margin-left:auto;color:var(--muted-foreground);font-size:12px;text-align:right}
nav{position:sticky;top:56px;z-index:9;display:flex;gap:4px;overflow-x:auto;padding:8px 16px;background:color-mix(in srgb,var(--background) 95%,transparent);backdrop-filter:blur(4px);border-bottom:1px solid var(--border)}
nav a{flex-shrink:0;padding:6px 12px;border-radius:8px;font-weight:500;text-decoration:none;color:var(--muted-foreground)}
nav a:hover{background:color-mix(in srgb,var(--primary) 10%,transparent);color:var(--primary)}
main{max-width:960px;margin:0 auto;padding:24px 16px 48px;display:flex;flex-direction:column;gap:40px}
.card{background:var(--card);border:1px solid var(--border);border-radius:calc(var(--radius) + 4px);box-shadow:0 1px 2px 0 rgb(0 0 0/.05)}
.tip{display:flex;gap:10px;align-items:flex-start;padding:12px;border-radius:calc(var(--radius) + 4px);border:1px solid color-mix(in srgb,var(--primary) 20%,transparent);background:color-mix(in srgb,var(--primary) 5%,transparent)}
.tip .icon{color:var(--primary);flex-shrink:0;margin-top:1px}
.stack{display:flex;flex-direction:column;gap:12px}.stack-sm{display:flex;flex-direction:column;gap:8px}.stack-xs{display:flex;flex-direction:column;gap:4px}
.narrow{max-width:576px}
.row{display:flex;align-items:center}.wrap{flex-wrap:wrap}.gap{gap:12px}.gap-sm{gap:6px}.grow{flex:1;min-width:0}.nowrap{white-space:nowrap}
.muted{color:var(--muted-foreground)}.small{font-size:12px}.strong{font-weight:500}.pre{white-space:pre-wrap}
.title{font-size:16px;font-weight:600;display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.label{font-size:12px;font-weight:600;color:var(--muted-foreground);text-transform:uppercase;letter-spacing:.04em;margin-bottom:6px}
.count-label{font-size:12px;font-weight:500;color:var(--muted-foreground);background:var(--secondary);border-radius:999px;padding:0 8px}
.empty{color:var(--muted-foreground);padding:16px;text-align:center;border:1px dashed var(--border);border-radius:calc(var(--radius) + 4px)}
.warning{color:var(--status-planned)}
.icon{width:16px;height:16px;flex-shrink:0}.icon-xs{width:12px;height:12px;flex-shrink:0}.icon-sm{width:20px;height:20px}.icon-lg{width:36px;height:36px}
.heart{color:var(--festive);margin-left:6px;vertical-align:-2px}
.photo{position:relative;display:inline-flex;flex-shrink:0;overflow:hidden;background:var(--muted)}
.photo img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
.placeholder{display:flex;width:100%;height:100%;align-items:center;justify-content:center;color:var(--muted-foreground)}
.avatar{width:40px;height:40px;border-radius:999px;background:var(--primary);color:var(--primary-foreground);font-weight:600}
.avatar .placeholder{color:inherit}
.avatar-sm{width:24px;height:24px;font-size:11px}.avatar-lg{width:56px;height:56px;font-size:22px}.avatar-xl{width:96px;height:96px;font-size:36px}
.square{border-radius:var(--radius)}
.list-avatar{background:var(--muted);color:var(--muted-foreground)}
.chip{display:inline-flex;align-items:center;gap:4px;height:24px;padding:0 10px;border-radius:999px;border:1px solid var(--border);background:var(--secondary);font-size:12px;font-weight:500;white-space:nowrap}
.chip .icon{width:12px;height:12px}
.chip.primary{border-color:color-mix(in srgb,var(--primary) 25%,transparent);background:color-mix(in srgb,var(--primary) 10%,transparent);color:var(--primary)}
.chip.festive{border-color:color-mix(in srgb,var(--festive) 30%,transparent);background:color-mix(in srgb,var(--festive) 12%,transparent);color:var(--festive)}
.chip.destructive{border-color:color-mix(in srgb,var(--destructive) 30%,transparent);background:color-mix(in srgb,var(--destructive) 10%,transparent);color:var(--destructive)}
.chip.available,.chip.planned,.chip.purchased{text-transform:uppercase;letter-spacing:.03em;font-weight:600}
.chip.available{border-color:color-mix(in srgb,var(--status-available) 30%,transparent);background:color-mix(in srgb,var(--status-available) 10%,transparent);color:var(--status-available)}
.chip.planned{border-color:color-mix(in srgb,var(--status-planned) 30%,transparent);background:color-mix(in srgb,var(--status-planned) 10%,transparent);color:var(--status-planned)}
.chip.purchased{border-color:color-mix(in srgb,var(--status-purchased) 30%,transparent);background:color-mix(in srgb,var(--status-purchased) 10%,transparent);color:var(--status-purchased)}
.link-btn{display:inline-flex;align-items:center;gap:6px;height:32px;padding:0 10px;border-radius:var(--radius);border:1px solid var(--border);font-size:12px;font-weight:500;text-decoration:none}
a.link-btn:hover{background:var(--accent)}
.link-btn .icon{width:14px;height:14px}
.item{display:flex;gap:16px;padding:16px;overflow:hidden}
.item-thumb{position:relative;flex-shrink:0}
.thumb{width:120px;height:120px;border-radius:var(--radius)}
.mini{width:48px;height:48px;border-radius:8px}
.count{position:absolute;right:6px;bottom:6px;display:inline-flex;align-items:center;gap:3px;padding:1px 6px;border-radius:999px;background:rgb(0 0 0/.6);color:#fff;font-size:10px}
.item-body{flex:1;min-width:0;display:flex;flex-direction:column;gap:6px}
.item-title{font-size:18px;font-weight:600}
.fields{display:flex;flex-wrap:wrap;gap:4px 12px;font-size:12px;color:var(--muted-foreground)}
.fields b{color:var(--foreground);font-weight:500}
.list-row{display:flex;align-items:center;gap:12px;padding:8px 12px}
.profile{display:flex;gap:20px;padding:20px;align-items:flex-start}
.settings{display:grid;grid-template-columns:repeat(auto-fill,minmax(180px,1fr));gap:8px 16px;margin:8px 0 0}
.settings dt{font-size:12px;color:var(--muted-foreground)}.settings dd{margin:0;font-weight:500;word-break:break-word}
.tiles{display:flex;flex-wrap:wrap;justify-content:center;gap:16px;margin-bottom:16px}
.group-tile{width:250px;overflow:hidden;text-decoration:none;display:flex;flex-direction:column;transition:box-shadow .15s}
.group-tile:hover{box-shadow:0 0 0 2px color-mix(in srgb,var(--primary) 40%,transparent),0 4px 6px -1px rgb(0 0 0/.1)}
.tile-image{width:250px;height:250px;background:var(--primary)}
.tile-initial{font-size:150px;line-height:1;color:var(--primary-foreground)}
.tile-name{padding:16px;font-size:18px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.group-detail{padding:16px;display:flex;flex-direction:column;gap:14px}
.member{display:inline-flex;align-items:center;gap:6px;padding:4px 10px 4px 4px;border:1px solid var(--border);border-radius:999px;font-size:12px;font-weight:500;text-decoration:none}
.santa{padding:14px 16px;border-radius:var(--radius);background:linear-gradient(135deg,var(--primary),var(--primary-hover));color:var(--primary-foreground);display:flex;flex-direction:column;gap:4px}
footer{max-width:960px;margin:0 auto;padding:0 16px 32px;color:var(--muted-foreground);font-size:12px;text-align:center}
@media (max-width:599px){.item{flex-direction:column}.thumb{width:100%;height:220px}.profile{flex-direction:column}header .meta{display:none}}
`;

export const renderViewer = (data: ExportData, meta: ViewerMeta) => {
	const groupName = new Map(data.groups.map((g) => [g.id, g.name]));
	const partsTip =
		data.parts > 1
			? `<div class="tip">${ICON.info}<p>This export came in <b>${data.parts} parts</b>. Extract all of them into the same folder to see every photo.</p></div>`
			: '';

	return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="theme-color" content="#059669">
<title>Giftamizer data · ${esc(data.profile.name)}</title>
<style>${STYLES}</style>
</head>
<body>
<header>
	<span style="color:var(--primary);display:inline-flex">${giftIcon('icon-sm')}</span>
	<span class="brand">Giftamizer</span>
	<span class="meta">Your data · exported ${esc(meta.exportedOn)}</span>
</header>
<nav>
	<a href="#profile">Profile</a><a href="#items">My Items</a><a href="#lists">My Lists</a><a href="#groups">Groups</a><a href="#claims">Claims</a>
</nav>
<main>
	${partsTip}
	${profileSection(data)}
	${itemsSection(data)}
	${listsSection(data, groupName)}
	${groupsSection(data)}
	${claimsSection(data)}
</main>
<footer>Exported from Giftamizer on ${esc(meta.exportedOn)}. The same data is in data.json, and the photos are in the images folder.</footer>
</body>
</html>
`;
};
