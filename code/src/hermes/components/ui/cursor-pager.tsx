import { Button } from "@/components/ui/button"

/**
 * The pager under a cursor-paged list: how many entries the page shows, then
 * "First Page" and "Next" -- a cursor only reads forward, so there is no
 * "Previous". Renders nothing while the first page is the only one. With
 * `total` the count reads "Showing N of M"; without, "Showing N", followed by
 * "(more available)" while another page follows.
 */
function CursorPager({
  shown,
  total,
  noun,
  atFirstPage,
  hasMore,
  onFirstPage,
  onNext,
}: {
  shown: number
  total?: number
  noun: string
  atFirstPage: boolean
  hasMore: boolean
  onFirstPage: () => void
  onNext: () => void
}) {
  if (atFirstPage && !hasMore) return null
  return (
    <div className="flex flex-wrap items-center justify-between gap-2">
      <div className="text-sm" style={{ color: "var(--sg-text-muted)" }}>
        {total === undefined
          ? `Showing ${shown} ${noun}${hasMore ? " (more available)" : ""}`
          : `Showing ${shown} of ${total} ${noun}`}
      </div>
      <div className="flex gap-2">
        <Button variant="outline" size="sm" onClick={onFirstPage} disabled={atFirstPage}>
          First Page
        </Button>
        <Button variant="outline" size="sm" onClick={onNext} disabled={!hasMore}>
          Next
        </Button>
      </div>
    </div>
  )
}

export { CursorPager }
