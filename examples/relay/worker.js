import { relay, Space } from "../../relay/src/index.js";
import { authenticate } from "./auth.js";

export { Space };
export default relay({ authenticate });
