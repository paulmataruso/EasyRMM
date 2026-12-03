import { Suspense, use } from "react";
import { act, fireEvent, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { Link, MemoryRouter, useLocation } from "react-router";
import { useUrlState } from "./urlState";

function Filters() {
  const url = useUrlState();
  const { pathname, search } = useLocation();
  return (
    <>
      <button
        type="button"
        onClick={() => {
          url.set({ active: "false", status: null });
          url.set({ type: "InstallUpdates" });
        }}
      >
        Both
      </button>
      <button type="button" onClick={() => url.set({ type: null })}>
        Clear type
      </button>
      <Link to="/other">Other page</Link>
      <output>{pathname + search}</output>
    </>
  );
}

function Other() {
  const url = useUrlState();
  const { pathname, search } = useLocation();
  return (
    <>
      <button type="button" onClick={() => url.set({ view: "tags" })}>
        Tags
      </button>
      <output>{pathname + search}</output>
    </>
  );
}

function Pages() {
  return useLocation().pathname === "/other" ? <Other /> : <Filters />;
}

describe("useUrlState", () => {
  it("keeps both of two changes made before the page renders again", async () => {
    const user = userEvent.setup();
    render(
      <MemoryRouter initialEntries={["/patching?tab=jobs&status=Failed"]}>
        <Pages />
      </MemoryRouter>,
    );
    await user.click(screen.getByRole("button", { name: "Both" }));
    expect(screen.getByRole("status")).toHaveTextContent("/patching?tab=jobs&active=false&type=InstallUpdates");
    await user.click(screen.getByRole("button", { name: "Clear type" }));
    expect(screen.getByRole("status")).toHaveTextContent("/patching?tab=jobs&active=false");
  });

  it("builds a second change on the first while the page has not yet shown the first", async () => {
    // React renders a navigation as a transition: it can run the page's render for the new address and not put it on
    // the page yet, here because a part of the page is still loading for that address. The buttons on the page are
    // then still the old render's.
    let ready: () => void = () => {};
    const loading = new Promise<void>((resolve) => (ready = resolve));
    function Results() {
      if (useLocation().search.includes("status=Failed")) use(loading);
      return <p>Results</p>;
    }
    function Page() {
      const url = useUrlState();
      const { pathname, search } = useLocation();
      return (
        <>
          <button type="button" onClick={() => url.set({ status: "Failed" })}>
            Failed only
          </button>
          <button type="button" onClick={() => url.set({ type: "InstallUpdates" })}>
            Installs only
          </button>
          <button type="button" onClick={() => url.set({ status: null })}>
            Any status
          </button>
          <output>{pathname + search}</output>
          <Suspense fallback={<p>Loading</p>}>
            <Results />
          </Suspense>
        </>
      );
    }
    render(
      <MemoryRouter initialEntries={["/patching?tab=jobs"]}>
        <Page />
      </MemoryRouter>,
    );
    // Each press in an awaited act, so that a render left waiting is React's to pick up again.
    const press = (name: string) => act(async () => fireEvent.click(screen.getByRole("button", { name })));
    await press("Failed only");
    // The first change is asked for and not on the page.
    expect(screen.getByRole("status")).toHaveTextContent("/patching?tab=jobs");
    expect(screen.getByText("Results")).toBeInTheDocument();
    await press("Installs only");
    expect(screen.getByRole("status")).toHaveTextContent("/patching?tab=jobs");
    await act(async () => {
      ready();
      await loading;
    });
    expect(await screen.findByText("/patching?tab=jobs&status=Failed&type=InstallUpdates")).toBeInTheDocument();
    // Once the page has caught up, a change starts from what it shows.
    await press("Any status");
    expect(screen.getByRole("status")).toHaveTextContent("/patching?tab=jobs&type=InstallUpdates");
  });

  it("starts from the page's own parameters on another page", async () => {
    const user = userEvent.setup();
    render(
      <MemoryRouter initialEntries={["/patching"]}>
        <Pages />
      </MemoryRouter>,
    );
    await user.click(screen.getByRole("button", { name: "Both" }));
    await user.click(screen.getByRole("link", { name: "Other page" }));
    await user.click(screen.getByRole("button", { name: "Tags" }));
    expect(screen.getByRole("status")).toHaveTextContent("/other?view=tags");
  });
});
