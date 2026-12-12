import math


def reward_function(params):
    EPS = 1e-3

    if params["is_offtrack"]:
        return EPS

    previous_index, next_index = params["closest_waypoints"]
    previous_point = params["waypoints"][previous_index]
    next_point = params["waypoints"][next_index]

    track_direction = math.atan2(
        next_point[1] - previous_point[1],
        next_point[0] - previous_point[0],
    )
    heading = math.radians(params["heading"])
    forward_speed = params["speed"] * math.cos(heading - track_direction)

    reward = max(EPS, forward_speed)

    if params["progress"] >= 100.0:
        reward += 1000.0 / max(1, params["steps"])

    return float(reward)
