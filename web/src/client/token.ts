// The password from a sign-in link: /#token=<password>. A browser never sends the part
// after # to the server, so it is read here, taken out of the address bar, and passed
// on as ?token= to the page's own requests (the socket, the worker and the files API).
// Links with ?token= still work.

function readToken(): string | null {
	const fromHash = new URLSearchParams(location.hash.slice(1)).get('token');
	const fromSearch = new URLSearchParams(location.search).get('token');
	if (location.hash.includes('token=')) {
		history.replaceState(null, '', location.pathname + location.search);
	}
	return fromHash ?? fromSearch;
}

export const token: string | null = readToken();

/** The page's query string with the password added, for the page's own requests. */
export function searchWithToken(): string {
	const params = new URLSearchParams(location.search);
	if (token) params.set('token', token);
	const s = params.toString();
	return s ? `?${s}` : '';
}
