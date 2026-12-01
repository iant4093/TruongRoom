Synthetic, project-made camera look fixtures (S18a). Made by Tests/IndependentVerifier/s18_look.py generate
from the formulas of the S18 operator sheet, section 4 (TEST-LOOK-A/B and the identity look) and one hostile
file per validation rule; margin/ holds the Jacobian rule's two pairs (inside the cube, and outside it on
the face blue = 1), each one look just above the margin (accepted) and one just below (refused). They contain no camera, Canon or Adobe data and are never bundled in the app:
the app loads a look folder only when launched with -TRCameraLookTestDirectory <path> together with a
uitest preferences suite (ADR-083 item 2). expected.json holds the independent reader's outcome for each
file and, for the valid looks, OP-LOOK-1 evaluations computed by the Python reference (Float64, Float32
tables). The Swift reader and evaluator must agree with it.
