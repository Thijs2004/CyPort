# CyPort V3 — LiveContainer Fix Edition

V2 was tested by the user on the same device: the standalone IPA created and loaded imported saves; inside LiveContainer the Load Game menu failed with Short save path OFF and worked with it ON. With the option ON, a new manual save survived fully closing and reopening LiveContainer and loaded successfully. This isolates a path-handling problem in the LiveContainer environment. The precise internal REDengine path limit is not established.

V3 aims to make the verified short-path workaround automatic only for recognised LiveContainer guest layouts, keep the standalone path unchanged, retain explicit override and ZIP/conflict protection, reduce diagnostic logging, and show the selected and effective compatibility state. The V3 build itself still requires device regression testing. No user saves or proprietary game files belong in GitHub.
