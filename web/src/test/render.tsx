import type { ReactNode } from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, render } from "@testing-library/react";
import { MemoryRouter, useLocation, useNavigate } from "react-router";
import { AuthProvider } from "../auth/AuthContext";
import { ToastProvider } from "../components/Toast";
import { App, preloadPages } from "../App";

// The console fetches each page when first shown; tests have them all at once, so a page renders as soon as it is
// routed to.
await preloadPages();

let step: (delta: number) => void = () => {};
/** The browser's Back button, for the console rendered last. */
export function browserBack() {
  act(() => step(-1));
}

/** Shows the router location so tests can assert redirects. */
function LocationProbe() {
  const location = useLocation();
  const navigate = useNavigate();
  step = (delta) => void navigate(delta);
  return <output data-testid="location">{`${location.pathname}${location.search}`}</output>;
}

// gcTime Infinity schedules no garbage-collection timer, so none is left running when a test file ends.
export function testQueryClient(): QueryClient {
  return new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: Infinity }, mutations: { retry: false, gcTime: Infinity } } });
}

/** Renders children inside the same providers as main.tsx, at the given URL. */
export function renderWithProviders(children: ReactNode, path = "/") {
  const client = testQueryClient();
  return {
    client,
    ...render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[path]}>
          <ToastProvider>
            <AuthProvider>
              {children}
              <LocationProbe />
            </AuthProvider>
          </ToastProvider>
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  };
}

/** Renders the whole console at the given URL. */
export function renderApp(path = "/") {
  return renderWithProviders(<App />, path);
}
