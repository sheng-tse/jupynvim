# Language-server fixtures

The notebooks of this folder, and the two packages next to it in `tests/fixtures/lsp/`,
are the inputs for the real-server matrix (`tests/lib/lsp/matrix.lua`).
Every cell is named by its id, `c1` to `c8`, in document order.

| file | cells |
|---|---|
| `cells_py.ipynb` | c1 `import numpy as np`, `def helper():`, `return 1` (and one saved `execute_result`, so output rows exist); c2 markdown, `# Title` and `for x in y: words with both side bars`; c3 `x = np.arange(3)`, `y = helper()`, `x`; c4 `print(pd.DataFrame())` (a use above its import); c5 `import pandas as pd`; c6 `%matplotlib inline`, `!ls`, `np.arange?`, `z = np.zeros(2)`; c7 `%%bash`, `echo hi`; c8 `w = np.ar` (the completion target) |
| `cells_jl.ipynb` | c1 `using LinearAlgebra`, `helper() = 1`; c2 markdown; c3 `v = norm([3, 4])`, `helper()`; c4 `jnv_marker()` (above its `using`); c5 `using JnvKernelOnly`; c6 `]st` (a Pkg-mode cell); c7 `nor` (the completion target); c8 `jnv_marker()` (the docstring target) |
| `cells_r.ipynb` | c1 `library(jnvkernelonly)`, `helper <- function() 1`; c2 markdown; c3 `jnv_marker()`, `helper()`; c4 `med` (completion target for `median`) |
| `no_import.ipynb` | c1 `x = np.arange(3)`, with no import anywhere |

`../julia/JnvKernelOnly` and `../r/jnvkernelonly` are packages that only the
notebook kernel's own environment holds: the Julia project `kernelproj`
develops `JnvKernelOnly`, the R library `kernel-lib` has `jnvkernelonly`
installed. Each exports `jnv_marker`, whose documentation contains
`JNV_MARKER_DOC`. A language server that is not started in the kernel's
environment cannot resolve the name or show that text.

The matrix, its checks and the environments are described at the top of
`tests/lib/lsp/matrix.lua`. The environments are made by
`bash tests/lib/lsp/provision.sh DIR` (pinned versions, nothing global, the
home directory never written); `JUPYNVIM_TEST_LSP_ENV` names that folder.
