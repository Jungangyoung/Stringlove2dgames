function love.load()

    debug = false

    w = love.graphics.getWidth()
    h = love.graphics.getHeight()

    -- Platform
    platform = {}
    platform.tiles = {}

    -- Player
    player = {}
    player.image = love.graphics.newImage("Star.png")
    player.scale = 0.5

    player.width = player.image:getWidth() * player.scale
    player.height = player.image:getHeight() * player.scale

    player.x = w / 2 - player.width / 2
    player.y = -player.height

    player.speed = 300
    player.gravity = 1000
    player.jump_height = -700
    player.y_velocity = 0

    player.on_ground = false

    -- Smaller collision hitbox
    player.hitbox = {}

    player.hitbox.width = player.width * 0.6
    player.hitbox.height = player.height * 0.6

    player.hitbox.offset_x =
        (player.width - player.hitbox.width) / 2

    player.hitbox.offset_y =
        (player.height - player.hitbox.height) / 2

    -- Generate platform tiles
    for i = 0, math.floor(h / player.height) - 1 do

        for j = 0, math.floor(w / player.width) - 1 do

            if chance(0.5) then

                table.insert(platform.tiles, {
                    x = player.width * j,
                    y = player.height * i,
                    width = player.width,
                    height = player.height
                })

            end
        end
    end

end


-- Collision detection
function check_collision(a, b)

    local ax = a.x + a.hitbox.offset_x
    local ay = a.y + a.hitbox.offset_y

    local aw = a.hitbox.width
    local ah = a.hitbox.height

    return ax < b.x + b.width and
           ax + aw > b.x and
           ay < b.y + b.height and
           ay + ah > b.y

end


function love.update(dt)

    -- Horizontal movement
    local move_x = 0

    if love.keyboard.isDown("right") then
        move_x = player.speed * dt

    elseif love.keyboard.isDown("left") then
        move_x = -player.speed * dt
    end

    player.x = player.x + move_x

    -- Horizontal collision
    for _, tile in ipairs(platform.tiles) do

        if check_collision(player, tile) then

            if move_x > 0 then

                player.x = tile.x -
                    player.hitbox.width -
                    player.hitbox.offset_x

            elseif move_x < 0 then

                player.x = tile.x + tile.width -
                    player.hitbox.offset_x

            end
        end
    end

    -- Screen boundaries
    player.x = math.max(
        0,
        math.min(w - player.width, player.x)
    )

    -- Previous hitbox position
    local old_top =
        player.y + player.hitbox.offset_y

    local old_bottom =
        old_top + player.hitbox.height

    -- Gravity
    player.y_velocity =
        player.y_velocity + player.gravity * dt

    -- Vertical movement
    player.y = player.y + player.y_velocity * dt

    local new_top =
        player.y + player.hitbox.offset_y

    local new_bottom =
        new_top + player.hitbox.height

    player.on_ground = false

    -- Vertical collision
    for _, tile in ipairs(platform.tiles) do

        local horizontal_collision =
            player.x + player.hitbox.offset_x <
                tile.x + tile.width and

            player.x + player.hitbox.offset_x +
                player.hitbox.width > tile.x

        if horizontal_collision then

            -- Landing on top
            if player.y_velocity > 0 and
               old_bottom <= tile.y and
               new_bottom >= tile.y 
               then

                player.y =
                    tile.y -
                    player.hitbox.height -
                    player.hitbox.offset_y

                player.y_velocity = 0
                player.on_ground = true

            -- Hitting underside
            elseif player.y_velocity < 0 and
                   old_top >= tile.y + tile.height and
                   new_top <= tile.y + tile.height 
                   then

                player.y =
                    tile.y + tile.height -
                    player.hitbox.offset_y

                player.y_velocity = 0

            end
        end
    end

end


function love.keypressed(key)

    -- Jump
    if key == "up" and player.on_ground then

        player.y_velocity = player.jump_height
        player.on_ground = false

    end

    if key == "t" then
        debug = not debug
    end

end


function love.draw()

    love.graphics.clear(0, 0, 45 / 255, 1)

    -- Draw platform tiles
    love.graphics.setColor(1, 1, 1)

    for _, tile in ipairs(platform.tiles) do

        love.graphics.draw(
            player.image,
            tile.x,
            tile.y,
            0,
            player.scale,
            player.scale
        )

    end

    -- Draw player sprite
    love.graphics.setColor(1, 1, 1)

    love.graphics.draw(
        player.image,
        player.x,
        player.y,
        0,
        player.scale,
        player.scale
    )


    if debug then

        --HITBOX--

        -- Debug player
        love.graphics.setColor(1, 1, 1)

        love.graphics.rectangle(
            "line",
            player.x + player.hitbox.offset_x,
            player.y + player.hitbox.offset_y,
            player.hitbox.width,
            player.hitbox.height
        )

        love.graphics.setColor(1, 1, 1)

        -- Debug tile
        love.graphics.setColor(0, 1, 0)
        for _, tile in ipairs(platform.tiles) do
            love.graphics.rectangle(
                "line",
                tile.x,
                tile.y,
                tile.width,
                tile.height
            )
        end
        love.graphics.setColor(1, 1, 1)
    end
end


function chance(p)

    return love.math.random() < p

end
