// Check the docs sources named in the site manifest, without building the site
import { checkDocs } from "#lib/models/docs/check.server.ts";

try {
  const { pageCount, problems } = await checkDocs();
  for (const problem of problems) {
    console.error(problem);
  }
  if (problems.length === 0) {
    process.stdout.write(`Checked ${pageCount} docs pages\n`);
  } else {
    console.error(`Found ${problems.length} problems in the docs`);
    process.exitCode = 1;
  }
} catch (err) {
  console.error(err instanceof Error ? err.message : err);
  process.exitCode = 1;
}
