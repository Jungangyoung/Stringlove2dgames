
function love.load()

    resolustion_scale = 4
    screen_width = love.graphics.getWidth()
    screen_height = love.graphics.getHeight()

    star = {}
    star.image = love.graphics.newImage("images/Star.png")
    star.scale = 0.5 --multiply not divide!
    star.size = 192

    star.x = love.math.random(screen_width-star.size*star.scale)
    star.y = love.math.random(screen_height-star.size*star.scale)
    star.orientation = 0
    
    star.dx = 600
    star.dy = 600
    star.dr = 1.5*math.pi
   
end

function love.update(dt)

    local star_nx = star.x + star.dx*dt
    local star_ny = star.y + star.dy*dt

    star.orientation = star.orientation + star.dr*dt

    if star_nx < 0 or star_nx + star.size*star.scale >= screen_width then
        star.dx = -star.dx
    else 
        star.x = star_nx
    end
    if star_ny < 0 or star_ny + star.size*star.scale >= screen_height then
        star.dy = -star.dy
    else 
        star.y = star_ny
    end
    if star.orientation >= 2*math.pi then
        star.orientation = 0
    end

end

function love.draw()

    love.graphics.clear(0, 0, 45/255, 255)
    player_draw()

end

function player_draw()

    --satillite
    love.graphics.draw(star.image, star.x + star.size*star.scale/2, star.y + star.size*star.scale/2, 
                    star.orientation, star.scale, star.scale)
    love.graphics.draw(star.image, star.x + star.size*star.scale/2, star.y + star.size*star.scale/2, 
                    star.orientation+math.pi*2/3, star.scale, star.scale)
    love.graphics.draw(star.image, star.x + star.size*star.scale/2, star.y + star.size*star.scale/2, 
                    star.orientation+math.pi*4/3, star.scale, star.scale)
    --planet
    love.graphics.draw(star.image, star.x, star.y, 
                    0, star.scale, star.scale)
end

require("heartbeat").start()