import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  createClient: vi.fn(),
  createServiceRoleClient: vi.fn(),
  getUserRole: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({ createClient: mocks.createClient }));
vi.mock("@/lib/supabase/service-role", () => ({
  createServiceRoleClient: mocks.createServiceRoleClient,
}));
vi.mock("@/lib/auth/roles", () => ({ getUserRole: mocks.getUserRole }));

import { PATCH } from "./route";

const BOOKING_ID = "11111111-1111-1111-1111-111111111111";
const completedBooking = { id: BOOKING_ID, status: "completed" };

function bookingClient(result: { data: unknown; error: { message: string } | null }) {
  const query = {
    update: vi.fn().mockReturnThis(),
    eq: vi.fn().mockReturnThis(),
    select: vi.fn().mockReturnThis(),
    single: vi.fn().mockResolvedValue(result),
  };
  return { from: vi.fn(() => query), query };
}

async function invokePatch(body: unknown = { status: "completed" }) {
  return PATCH(
    new Request(`http://localhost/api/admin/activity-bookings/${BOOKING_ID}`, {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }),
    { params: Promise.resolve({ id: BOOKING_ID }) },
  );
}

describe("PATCH /api/admin/activity-bookings/[id]", () => {
  const sessionClient = bookingClient({
    data: null,
    error: { message: "permission denied for table activity_bookings" },
  });
  const serviceClient = bookingClient({ data: completedBooking, error: null });

  beforeEach(() => {
    vi.clearAllMocks();
    mocks.createClient.mockResolvedValue(sessionClient);
    mocks.createServiceRoleClient.mockReturnValue(serviceClient);
    mocks.getUserRole.mockResolvedValue("admin");
  });

  it("completes the booking when the admin session has no booking write grant", async () => {
    const response = await invokePatch();

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(completedBooking);
    expect(mocks.getUserRole).toHaveBeenCalledWith(sessionClient);
    expect(sessionClient.from).not.toHaveBeenCalled();
    expect(serviceClient.from).toHaveBeenCalledWith("activity_bookings");
    expect(serviceClient.query.update).toHaveBeenCalledWith({ status: "completed" });
    expect(serviceClient.query.eq).toHaveBeenCalledWith("id", BOOKING_ID);
  });

  it.each(["guest", "user", "vendor"])("rejects a %s before creating a privileged client", async role => {
    mocks.getUserRole.mockResolvedValue(role);

    const response = await invokePatch();

    expect(response.status).toBe(403);
    expect(mocks.createServiceRoleClient).not.toHaveBeenCalled();
    expect(serviceClient.from).not.toHaveBeenCalled();
  });

  it.each([{ status: "cancelled" }, { status: "completed", user_id: "other-user" }])(
    "rejects unsupported mutations before creating a privileged client: %j",
    async body => {
      const response = await invokePatch(body);

      expect(response.status).toBe(400);
      expect(mocks.createServiceRoleClient).not.toHaveBeenCalled();
      expect(serviceClient.from).not.toHaveBeenCalled();
    },
  );
});
